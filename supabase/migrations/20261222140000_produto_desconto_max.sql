-- Desconto máximo por produto (em R$ por unidade). Acima disso o PDV pede o
-- PIN de um gerente, como já faz com o limite geral em %.
-- Primeiro uso: Cachaça Porto Faria Reserva Especial 750ml, teto de R$ 94.
alter table produtos add column if not exists desconto_max numeric(10,2);
comment on column produtos.desconto_max is 'Desconto máximo sem PIN de gerente, em R$ por unidade. Nulo = vale o limite geral em % (pdv_desconto_max_percent).';

update produtos set desconto_max = 94 where nome = 'CACHAÇA PORTO FARIA RESERVA ESPECIAL 750ML (ESTOJO)';

CREATE OR REPLACE FUNCTION public.pdv_finalizar_venda(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  v_limite numeric; v_permitido numeric; v_tem_teto boolean;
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

  select round(coalesce(sum((i ->> 'qtd')::integer * (i ->> 'preco')::numeric), 0), 2) into v_sub
    from jsonb_array_elements(v_itens) i where coalesce((i ->> 'qtd')::integer, 0) > 0;
  v_taxa := case when v_ifood then 0 else round(greatest(coalesce((p ->> 'taxa')::numeric, 0), 0), 2) end;
  v_desc := case when v_ifood then 0 else round(least(greatest(coalesce((p ->> 'desconto')::numeric, 0), 0), v_sub + v_taxa), 2) end;
  v_total := round(v_sub + v_taxa - v_desc, 2);

  -- Desconto permitido sem gerente: produto com teto próprio (desconto_max,
  -- R$ por unidade) usa o teto; os demais, o limite geral em % sobre o valor.
  v_limite := pdv_cfg('pdv_desconto_max_percent', 10);
  select round(coalesce(sum(case when pr.desconto_max is not null
                                 then least(pr.desconto_max, (i ->> 'preco')::numeric) * (i ->> 'qtd')::integer
                                 else (i ->> 'qtd')::integer * (i ->> 'preco')::numeric * v_limite / 100 end), 0)
               + v_taxa * v_limite / 100, 2),
         coalesce(bool_or(pr.desconto_max is not null), false)
    into v_permitido, v_tem_teto
    from jsonb_array_elements(v_itens) i
    left join produtos pr on pr.id = nullif(i ->> 'produto_id', '')::bigint
   where coalesce((i ->> 'qtd')::integer, 0) > 0;
  if v_desc > 0 and v_desc > v_permitido + 0.01 then
    g := _pdv_gerente_pin(p ->> 'pin_gerente');
    if g.id is null then
      if coalesce(p ->> 'pin_gerente', '') <> '' then
        perform _pdv_evento(c.id, v_oper, 'pin_gerente_incorreto', v_desc, v_comanda, null, jsonb_build_object('acao', 'desconto'));
      end if;
      if v_tem_teto then
        raise exception 'GERENTE: desconto de R$ % passa do máximo permitido para esta venda (R$ %). Precisa do PIN de um gerente.',
          to_char(v_desc, 'FM999990D00'), to_char(v_permitido, 'FM999990D00');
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
$function$;
