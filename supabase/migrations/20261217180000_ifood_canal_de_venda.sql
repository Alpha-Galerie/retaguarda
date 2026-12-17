-- =====================================================================
-- iFood como canal de venda
--
-- A loja abriu no iFood em 2026-12-17. A partir daqui o sistema guarda:
--   1. por produto: se está no iFood e o preço cadastrado lá
--      (produtos.no_ifood, produtos.preco_ifood);
--   2. o que o iFood desconta por venda (configuracoes.ifood_taxa_percent)
--      e a descrição da loja no app (configuracoes.ifood_descricao);
--   3. no PDV: o pedido que chegou pelo iFood é lançado com a forma
--      "ifood" — baixa o estoque como qualquer venda, fica com
--      origem = 'ifood', guarda o código do pedido no iFood e a taxa
--      estimada, e NÃO entra na conferência da gaveta (o dinheiro vem
--      do repasse do iFood, não do caixa).
-- =====================================================================

-- 1. Produto ---------------------------------------------------------------
alter table public.produtos add column if not exists no_ifood boolean not null default false;
alter table public.produtos add column if not exists preco_ifood numeric(10,2);
alter table public.produtos drop constraint if exists produtos_preco_ifood_check;
alter table public.produtos add constraint produtos_preco_ifood_check check (preco_ifood is null or preco_ifood >= 0);
comment on column public.produtos.no_ifood is 'Produto cadastrado e à venda no iFood.';
comment on column public.produtos.preco_ifood is 'Preço cadastrado no iFood (já cobre a taxa do app). Vazio = usa o preço da loja.';

-- 2. Pedido ----------------------------------------------------------------
alter table public.pedidos add column if not exists ifood_codigo text;
alter table public.pedidos add column if not exists ifood_taxa numeric(12,2);
comment on column public.pedidos.ifood_codigo is 'Número/código do pedido no iFood (lançado no PDV).';
comment on column public.pedidos.ifood_taxa is 'Taxa estimada do iFood sobre este pedido (total x ifood_taxa_percent).';

-- 3. Configuração ----------------------------------------------------------
insert into public.configuracoes (chave, valor, descricao)
select 'ifood_taxa_percent', '26.2', 'Quanto o iFood desconta de cada venda (%). Plano Entrega ≈ 26,2; Plano Básico ≈ 15,2.'
where not exists (select 1 from public.configuracoes where chave = 'ifood_taxa_percent');

insert into public.configuracoes (chave, valor, descricao)
select 'ifood_descricao',
       'Alpha Galerie: conveniência em Alphaville/Barueri, há mais de 10 anos no bairro. Cerveja trincando de gelada (Heineken, Corona, Brahma), vodka Smirnoff, água e macarrão pra matar a fome da madrugada. Aberto até mais tarde, pra quando todo mundo já fechou e a resenha ainda não acabou. Pediu, chegou rápido e gelado. Venda proibida para menores de 18 anos. Beba com moderação.',
       'Descrição da loja no iFood (até 400 caracteres).'
where not exists (select 1 from public.configuracoes where chave = 'ifood_descricao');

-- 4. Pagamento "ifood" no PDV ----------------------------------------------
alter table public.pdv_pagamentos drop constraint if exists pdv_pagamentos_forma_check;
alter table public.pdv_pagamentos add constraint pdv_pagamentos_forma_check
  check (forma in ('dinheiro', 'pix', 'debito', 'credito', 'ifood'));

-- p = { numero, caixa_id, operador_id, comanda_id?, cliente_nome, cliente_whatsapp?,
--       forma: dinheiro|pix|debito|credito|ifood, ifood_codigo?, taxa, desconto,
--       pin_gerente?, observacoes,
--       itens: [{ produto_id?, variacao_id?, nome, codigo?, qtd, preco }] }
create or replace function public.pdv_finalizar_venda(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $fn$
declare
  v_numero  text  := nullif(trim(p ->> 'numero'), '');
  v_itens   jsonb := coalesce(p -> 'itens', '[]'::jsonb);
  v_forma   text  := p ->> 'forma';
  v_comanda uuid  := nullif(p ->> 'comanda_id', '')::uuid;
  v_oper    uuid  := nullif(p ->> 'operador_id', '')::uuid;
  v_ifood   boolean := (p ->> 'forma') = 'ifood';
  v_icod    text  := nullif(trim(p ->> 'ifood_codigo'), '');
  c pdv_caixas; g pdv_operadores;
  v_id bigint; v_baixou boolean; v_neg jsonb;
  v_sub numeric; v_taxa numeric; v_desc numeric; v_total numeric; v_pago numeric; v_final numeric;
  v_limite numeric;
  v_whats text := regexp_replace(coalesce(p ->> 'cliente_whatsapp', ''), '\D', '', 'g');
begin
  if not is_pdv() then raise exception 'Sem permissão para registrar vendas no PDV' using errcode = '42501'; end if;
  if v_numero is null then raise exception 'Número da venda obrigatório'; end if;

  select id into v_id from pedidos where numero = v_numero;
  if found then
    return jsonb_build_object('id', v_id, 'numero', v_numero, 'duplicado', true, 'negativos', '[]'::jsonb);
  end if;

  c := _pdv_caixa_aberto();
  if c.id is null or c.id::text is distinct from (p ->> 'caixa_id') then
    raise exception 'CAIXA: o caixa não está aberto. Abra o caixa para vender.';
  end if;
  if v_oper is null or not exists (select 1 from pdv_operadores where id = v_oper and ativo) then
    raise exception 'Operador não identificado';
  end if;
  if v_forma not in ('dinheiro', 'pix', 'debito', 'credito', 'ifood') then raise exception 'Forma de pagamento inválida'; end if;
  if jsonb_typeof(v_itens) <> 'array' or jsonb_array_length(v_itens) = 0 then raise exception 'Venda sem itens'; end if;

  if v_ifood then
    if v_icod is null then raise exception 'Informe o número do pedido no iFood'; end if;
    if exists (select 1 from pedidos where origem = 'ifood' and ifood_codigo = v_icod
                 and status_base(status) <> 'cancelado') then
      raise exception 'O pedido iFood % já foi lançado', v_icod;
    end if;
  end if;

  -- Totais recalculados aqui: o PDV não decide o valor da venda.
  select round(coalesce(sum((i ->> 'qtd')::integer * (i ->> 'preco')::numeric), 0), 2) into v_sub
    from jsonb_array_elements(v_itens) i where coalesce((i ->> 'qtd')::integer, 0) > 0;
  -- Pedido iFood: o preço e as promoções são os do app; aqui não há taxa
  -- de serviço nem desconto de balcão.
  v_taxa := case when v_ifood then 0 else round(greatest(coalesce((p ->> 'taxa')::numeric, 0), 0), 2) end;
  v_desc := case when v_ifood then 0 else round(least(greatest(coalesce((p ->> 'desconto')::numeric, 0), 0), v_sub + v_taxa), 2) end;
  v_total := round(v_sub + v_taxa - v_desc, 2);

  v_limite := pdv_cfg('pdv_desconto_max_percent', 10);
  if v_desc > 0 and v_desc > round((v_sub + v_taxa) * v_limite / 100, 2) + 0.01 then
    g := _pdv_gerente_pin(p ->> 'pin_gerente');
    if g.id is null then
      if coalesce(p ->> 'pin_gerente', '') <> '' then
        perform _pdv_evento(c.id, v_oper, 'pin_gerente_incorreto', v_desc, v_comanda, null, jsonb_build_object('acao', 'desconto'));
      end if;
      raise exception 'GERENTE: desconto acima de % por cento precisa do PIN de um gerente', v_limite;
    end if;
  end if;

  if v_comanda is not null then
    if v_ifood then raise exception 'Pedido iFood não pode ser fechado numa comanda'; end if;
    perform 1 from pdv_comandas where id = v_comanda and status = 'aberta' for update;
    if not found then raise exception 'Esta comanda já foi fechada ou cancelada'; end if;
    select coalesce(sum(valor), 0) into v_pago from pdv_pagamentos
     where comanda_id = v_comanda and pedido_id is null and not estornado;
  else
    v_pago := 0;
  end if;
  v_final := round(v_total - v_pago, 2);
  if v_final < -0.01 then
    raise exception 'Os pagamentos parciais (%) passam do total da conta (%). Estorne o excesso.', v_pago, v_total;
  end if;

  insert into pedidos (numero, cliente_nome, cliente_whatsapp, subtotal, frete, total, forma_pagamento,
                       tipo_entrega, observacoes, status, origem, caixa_id, operador_id, desconto_pdv, taxa_servico,
                       ifood_codigo, ifood_taxa)
  values (v_numero,
          coalesce(nullif(trim(p ->> 'cliente_nome'), ''), case when v_ifood then 'iFood' else 'Balcão' end),
          v_whats, v_sub, 0, v_total,
          case when v_forma in ('debito', 'credito') then 'cartao' else v_forma end,
          case when v_ifood then 'delivery' else 'retirada' end,
          nullif(p ->> 'observacoes', ''), 'novo',
          case when v_ifood then 'ifood' else 'pdv' end,
          c.id, v_oper, v_desc, v_taxa,
          case when v_ifood then v_icod end,
          case when v_ifood then round(v_total * pdv_cfg('ifood_taxa_percent', 26.2) / 100, 2) end)
  returning id into v_id;

  insert into pedido_itens (pedido_id, produto_id, variacao_id, produto_nome, produto_codigo, quantidade, preco_unitario, subtotal)
  select v_id, nullif(i ->> 'produto_id', '')::bigint, nullif(i ->> 'variacao_id', '')::bigint,
         coalesce(nullif(i ->> 'nome', ''), 'Item'), nullif(i ->> 'codigo', ''),
         (i ->> 'qtd')::integer, round((i ->> 'preco')::numeric, 2),
         round((i ->> 'qtd')::integer * (i ->> 'preco')::numeric, 2)
    from jsonb_array_elements(v_itens) i where coalesce((i ->> 'qtd')::integer, 0) > 0;

  if v_comanda is not null then
    update pdv_pagamentos set pedido_id = v_id where comanda_id = v_comanda and pedido_id is null and not estornado;
  end if;
  if v_final > 0 then
    insert into pdv_pagamentos (caixa_id, pedido_id, comanda_id, forma, valor, operador_id)
    values (c.id, v_id, v_comanda, v_forma, v_final, v_oper);
  end if;

  update pedidos set status = 'pago' where id = v_id returning estoque_baixado into v_baixou;
  if not coalesce(v_baixou, false) then
    raise exception 'Não foi possível baixar o estoque desta venda. Nada foi gravado — tente novamente.';
  end if;

  if v_comanda is not null then
    update pdv_comandas set status = 'fechada', fechada_em = now(), atualizado_em = now(), pedido_id = v_id where id = v_comanda;
  end if;
  if v_desc > 0 then
    perform _pdv_evento(c.id, v_oper, 'desconto', v_desc, v_comanda, v_id,
      jsonb_build_object('percentual', round(v_desc * 100 / nullif(v_sub + v_taxa, 0), 1)), g.id);
  end if;

  select jsonb_agg(jsonb_build_object('nome', x.nome, 'estoque', x.estoque)) into v_neg from (
    select distinct pr.nome || coalesce(' · ' || va.nome, '') as nome, coalesce(va.estoque, pr.estoque) as estoque
      from pedido_itens it join produtos pr on pr.id = it.produto_id
      left join variacoes va on va.id = it.variacao_id
     where it.pedido_id = v_id and coalesce(va.estoque, pr.estoque) < 0) x;

  return jsonb_build_object('id', v_id, 'numero', v_numero, 'duplicado', false, 'total', v_total,
                            'recebido_agora', greatest(v_final, 0), 'negativos', coalesce(v_neg, '[]'::jsonb));
end;
$fn$;
revoke all on function public.pdv_finalizar_venda(jsonb) from public, anon;
grant execute on function public.pdv_finalizar_venda(jsonb) to authenticated;

-- 5. Resumo do caixa mostra o iFood à parte ---------------------------------
-- (pdv_caixa_fechar e pdv_caixa_previa só somam dinheiro/pix/débito/crédito,
--  então o iFood já fica fora da conferência sem precisar mudar nada lá.)
do $$
declare v_def text;
begin
  select pg_get_functiondef('public.pdv_caixa_resumo(uuid)'::regprocedure) into v_def;
  if v_def not like '%''ifood''%' then
    v_def := replace(v_def,
      $r$'credito',  (select coalesce(sum(valor), 0) from pags where forma = 'credito'),$r$,
      $r$'credito',  (select coalesce(sum(valor), 0) from pags where forma = 'credito'),
       'ifood',    (select coalesce(sum(valor), 0) from pags where forma = 'ifood'),
       'ifood_qtd', (select count(*) from vendas where origem = 'ifood'),
       'ifood_taxa_estimada', (select coalesce(sum(ifood_taxa), 0) from vendas where origem = 'ifood'),$r$);
    if v_def not like '%''ifood''%' then
      raise exception 'pdv_caixa_resumo mudou: ajuste esta migration';
    end if;
    execute v_def;
  end if;
end $$;
