-- =====================================================================
-- Caixa do PDV com antifraude
--
-- Quebra de caixa acontece quando o dinheiro da gaveta (ou o total da
-- maquininha) não bate com o que foi vendido — por erro ou desvio: venda
-- de cartão registrada como dinheiro e o dinheiro sai da gaveta, item
-- lançado e apagado depois que o cliente pagou, desconto "dado" ao
-- amigo, comanda cancelada com o dinheiro no bolso.
--
-- Regras:
--   * Toda venda pertence a um CAIXA aberto e a um OPERADOR identificado
--     por PIN. Sem caixa aberto, o banco recusa a venda.
--   * O dinheiro e cada forma de pagamento (Pix, débito, crédito) ficam
--     registrados em pdv_pagamentos na hora em que entram — inclusive os
--     pagamentos parciais de comanda.
--   * Fechamento com CONFERÊNCIA CEGA: o operador informa o que contou na
--     gaveta e o total de cada forma na maquininha/banco SEM ver o
--     esperado. Divergência acima da tolerância na 1ª tentativa: o
--     sistema só manda recontar (não diz quanto nem para que lado). Na 2ª,
--     só fecha com justificativa + PIN de gerente, e fica marcado.
--   * Precisam de PIN de gerente: sangria, desconto acima do limite,
--     estorno de pagamento parcial, cancelamento de comanda com itens.
--   * Itens removidos, gaveta "limpa", PIN errado etc. vão para
--     pdv_eventos e aparecem no relatório de fechamento.
--   * Nada disso é legível/gravável direto pelo PDV: só por funções que
--     validam cada passo. O operador não consegue consultar o esperado.
-- =====================================================================

-- ---------- Configurações padrão ----------
insert into configuracoes (chave, valor, descricao)
values ('pdv_tolerancia_caixa', '2', 'PDV: diferença máxima (R$) aceita por forma de pagamento no fechamento do caixa.'),
       ('pdv_desconto_max_percent', '10', 'PDV: desconto acima desta % exige PIN de gerente.')
on conflict (chave) do nothing;

create or replace function public.pdv_cfg(p_chave text, p_padrao numeric)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(trim(valor::text), '')::numeric from configuracoes where chave = p_chave), p_padrao);
$$;

-- ---------- Operadores ----------
create table if not exists public.pdv_operadores (
  id        uuid primary key default gen_random_uuid(),
  nome      text not null,
  pin_hash  text not null,
  nivel     text not null default 'operador' check (nivel in ('operador', 'gerente')),
  ativo     boolean not null default true,
  criado_em timestamptz not null default now()
);
alter table public.pdv_operadores enable row level security;
drop policy if exists pdv_operadores_admin on public.pdv_operadores;
create policy pdv_operadores_admin on public.pdv_operadores
  for select to authenticated using (public.is_admin());
revoke all on public.pdv_operadores from anon;
revoke insert, update, delete, truncate on public.pdv_operadores from authenticated;
revoke select on public.pdv_operadores from authenticated;
grant select (id, nome, nivel, ativo, criado_em) on public.pdv_operadores to authenticated;

-- ---------- Caixas ----------
create table if not exists public.pdv_caixas (
  id            uuid primary key default gen_random_uuid(),
  operador_id   uuid not null references public.pdv_operadores(id),
  aberto_em     timestamptz not null default now(),
  fundo_troco   numeric(12,2) not null default 0,
  status        text not null default 'aberto' check (status in ('aberto', 'fechado')),
  fechado_em    timestamptz,
  fechado_por   uuid references public.pdv_operadores(id),
  tentativas    integer not null default 0,
  contado       jsonb,
  esperado      jsonb,
  diferenca     jsonb,
  diferenca_total numeric(12,2),
  com_diferenca boolean not null default false,
  justificativa text,
  aprovado_por  uuid references public.pdv_operadores(id),
  resumo        jsonb
);
create unique index if not exists uq_pdv_um_caixa_aberto on public.pdv_caixas ((true)) where status = 'aberto';
create index if not exists idx_pdv_caixas_data on public.pdv_caixas (aberto_em desc);

create table if not exists public.pdv_caixa_movimentos (
  id            bigint generated always as identity primary key,
  caixa_id      uuid not null references public.pdv_caixas(id),
  tipo          text not null check (tipo in ('sangria', 'suprimento')),
  valor         numeric(12,2) not null check (valor > 0),
  motivo        text,
  operador_id   uuid references public.pdv_operadores(id),
  autorizado_por uuid references public.pdv_operadores(id),
  criado_em     timestamptz not null default now()
);

create table if not exists public.pdv_pagamentos (
  id             bigint generated always as identity primary key,
  caixa_id       uuid not null references public.pdv_caixas(id),
  pedido_id      bigint references public.pedidos(id) on delete set null,
  comanda_id     uuid,
  forma          text not null check (forma in ('dinheiro', 'pix', 'debito', 'credito')),
  valor          numeric(12,2) not null check (valor > 0),
  operador_id    uuid references public.pdv_operadores(id),
  criado_em      timestamptz not null default now(),
  estornado      boolean not null default false,
  estornado_em   timestamptz,
  estornado_por  uuid references public.pdv_operadores(id),
  motivo_estorno text
);
create index if not exists idx_pdv_pag_caixa on public.pdv_pagamentos (caixa_id);
create index if not exists idx_pdv_pag_comanda on public.pdv_pagamentos (comanda_id) where pedido_id is null;
create index if not exists idx_pdv_pag_pedido on public.pdv_pagamentos (pedido_id);

create table if not exists public.pdv_eventos (
  id             bigint generated always as identity primary key,
  criado_em      timestamptz not null default now(),
  caixa_id       uuid references public.pdv_caixas(id),
  operador_id    uuid references public.pdv_operadores(id),
  autorizado_por uuid references public.pdv_operadores(id),
  tipo           text not null,
  comanda_id     uuid,
  pedido_id      bigint,
  valor          numeric(12,2),
  detalhe        jsonb
);
create index if not exists idx_pdv_eventos_caixa on public.pdv_eventos (caixa_id, criado_em);

alter table public.pedidos add column if not exists caixa_id uuid references public.pdv_caixas(id);
alter table public.pedidos add column if not exists operador_id uuid references public.pdv_operadores(id);
alter table public.pedidos add column if not exists desconto_pdv numeric(12,2);
alter table public.pedidos add column if not exists taxa_servico numeric(12,2);
create index if not exists idx_pedidos_caixa on public.pedidos (caixa_id) where caixa_id is not null;

-- Só a administração lê direto; o PDV passa sempre pelas funções.
do $$
declare t text;
begin
  foreach t in array array['pdv_caixas', 'pdv_caixa_movimentos', 'pdv_pagamentos', 'pdv_eventos'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_admin', t);
    execute format('create policy %I on public.%I for select to authenticated using (public.is_admin())', t || '_admin', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('revoke insert, update, delete, truncate on public.%I from authenticated', t);
    execute format('grant select on public.%I to authenticated', t);
  end loop;
end $$;

-- ---------- Funções internas ----------
create or replace function public._pdv_operador_pin(p_operador uuid, p_pin text)
returns pdv_operadores language plpgsql stable security definer set search_path = public, extensions as $$
declare o pdv_operadores;
begin
  select * into o from pdv_operadores
   where id = p_operador and ativo and pin_hash = extensions.crypt(coalesce(p_pin, ''), pin_hash);
  return o;
end $$;

create or replace function public._pdv_gerente_pin(p_pin text)
returns pdv_operadores language plpgsql stable security definer set search_path = public, extensions as $$
declare o pdv_operadores;
begin
  if coalesce(p_pin, '') = '' then return null; end if;
  select * into o from pdv_operadores
   where ativo and nivel = 'gerente' and pin_hash = extensions.crypt(p_pin, pin_hash)
   limit 1;
  return o;
end $$;

create or replace function public._pdv_caixa_aberto()
returns pdv_caixas language sql stable security definer set search_path = public as $$
  select * from pdv_caixas where status = 'aberto' limit 1;
$$;

create or replace function public._pdv_evento(p_caixa uuid, p_operador uuid, p_tipo text, p_valor numeric,
  p_comanda uuid default null, p_pedido bigint default null, p_detalhe jsonb default null, p_autorizado uuid default null)
returns void language sql security definer set search_path = public as $$
  insert into pdv_eventos (caixa_id, operador_id, tipo, valor, comanda_id, pedido_id, detalhe, autorizado_por)
  values (p_caixa, p_operador, p_tipo, p_valor, p_comanda, p_pedido, p_detalhe, p_autorizado);
$$;

do $$
declare f text;
begin
  foreach f in array array['_pdv_operador_pin(uuid,text)', '_pdv_gerente_pin(text)', '_pdv_caixa_aberto()',
    '_pdv_evento(uuid,uuid,text,numeric,uuid,bigint,jsonb,uuid)', 'pdv_cfg(text,numeric)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon, authenticated';
  end loop;
end $$;

-- ---------- Operadores: cadastro (admin) e uso (PDV) ----------
create or replace function public.pdv_operador_salvar(p_id uuid, p_nome text, p_pin text, p_nivel text, p_ativo boolean)
returns uuid language plpgsql security definer set search_path = public, extensions as $$
declare v_id uuid := p_id;
begin
  if not is_admin() then raise exception 'Só a administração cadastra operadores' using errcode = '42501'; end if;
  if coalesce(trim(p_nome), '') = '' then raise exception 'Informe o nome'; end if;
  if p_nivel not in ('operador', 'gerente') then raise exception 'Nível inválido'; end if;
  if p_pin is not null and p_pin <> '' then
    if p_pin !~ '^[0-9]{4,6}$' then raise exception 'O PIN deve ter de 4 a 6 números'; end if;
    -- O PIN do gerente autoriza sozinho: não pode repetir.
    if exists (select 1 from pdv_operadores where ativo and id is distinct from p_id
                and pin_hash = extensions.crypt(p_pin, pin_hash)) then
      raise exception 'Este PIN já é usado por outro operador. Escolha outro.';
    end if;
  elsif p_id is null then
    raise exception 'Informe o PIN';
  end if;

  if p_id is null then
    insert into pdv_operadores (nome, pin_hash, nivel, ativo)
    values (trim(p_nome), extensions.crypt(p_pin, extensions.gen_salt('bf')), p_nivel, coalesce(p_ativo, true))
    returning id into v_id;
  else
    update pdv_operadores
       set nome = trim(p_nome), nivel = p_nivel, ativo = coalesce(p_ativo, ativo),
           pin_hash = case when coalesce(p_pin, '') <> '' then extensions.crypt(p_pin, extensions.gen_salt('bf')) else pin_hash end
     where id = p_id;
  end if;
  return v_id;
end $$;

create or replace function public.pdv_operadores_listar()
returns table (id uuid, nome text, nivel text)
language sql stable security definer set search_path = public as $$
  select o.id, o.nome, o.nivel from pdv_operadores o where o.ativo and is_pdv() order by o.nome;
$$;

create or replace function public.pdv_entrar(p_operador uuid, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare o pdv_operadores; c pdv_caixas;
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  o := _pdv_operador_pin(p_operador, p_pin);
  c := _pdv_caixa_aberto();
  if o.id is null then
    perform _pdv_evento(c.id, p_operador, 'pin_incorreto', null);
    return jsonb_build_object('ok', false);
  end if;
  perform _pdv_evento(c.id, o.id, 'operador_entrou', null);
  return jsonb_build_object('ok', true, 'id', o.id, 'nome', o.nome, 'nivel', o.nivel);
end $$;

-- Estado do caixa SEM valores (o operador não pode saber o esperado).
create or replace function public.pdv_caixa_atual()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c pdv_caixas;
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  c := _pdv_caixa_aberto();
  if c.id is null then return null; end if;
  return jsonb_build_object('id', c.id, 'aberto_em', c.aberto_em, 'tentativas', c.tentativas,
    'operador', (select nome from pdv_operadores where id = c.operador_id));
end $$;

create or replace function public.pdv_caixa_abrir(p_operador uuid, p_pin text, p_fundo numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare o pdv_operadores; v_id uuid;
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  o := _pdv_operador_pin(p_operador, p_pin);
  if o.id is null then
    perform _pdv_evento(null, p_operador, 'pin_incorreto', null);
    raise exception 'PIN incorreto';
  end if;
  if (_pdv_caixa_aberto()).id is not null then raise exception 'Já existe um caixa aberto'; end if;
  if coalesce(p_fundo, 0) < 0 then raise exception 'Fundo de troco inválido'; end if;
  insert into pdv_caixas (operador_id, fundo_troco) values (o.id, round(coalesce(p_fundo, 0), 2)) returning id into v_id;
  perform _pdv_evento(v_id, o.id, 'caixa_aberto', round(coalesce(p_fundo, 0), 2));
  return jsonb_build_object('id', v_id);
end $$;

-- Sangria (tirar dinheiro da gaveta) exige gerente; suprimento (pôr troco) não.
create or replace function public.pdv_caixa_movimento(p_operador uuid, p_tipo text, p_valor numeric, p_motivo text, p_pin_gerente text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c pdv_caixas; g pdv_operadores;
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  c := _pdv_caixa_aberto();
  if c.id is null then raise exception 'Nenhum caixa aberto'; end if;
  if p_tipo not in ('sangria', 'suprimento') then raise exception 'Tipo inválido'; end if;
  if coalesce(p_valor, 0) <= 0 then raise exception 'Valor inválido'; end if;
  if p_tipo = 'sangria' then
    g := _pdv_gerente_pin(p_pin_gerente);
    if g.id is null then
      perform _pdv_evento(c.id, p_operador, 'pin_gerente_incorreto', p_valor, null, null, jsonb_build_object('acao', 'sangria'));
      raise exception 'GERENTE: sangria precisa do PIN de um gerente';
    end if;
  end if;
  insert into pdv_caixa_movimentos (caixa_id, tipo, valor, motivo, operador_id, autorizado_por)
  values (c.id, p_tipo, round(p_valor, 2), nullif(trim(p_motivo), ''), p_operador, g.id);
  return jsonb_build_object('ok', true);
end $$;

-- Pagamento parcial de comanda: entra no caixa na hora em que é recebido.
create or replace function public.pdv_pagamento_parcial(p_operador uuid, p_comanda uuid, p_forma text, p_valor numeric)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c pdv_caixas; v_id bigint;
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  c := _pdv_caixa_aberto();
  if c.id is null then raise exception 'CAIXA: abra o caixa antes de receber'; end if;
  if not exists (select 1 from pdv_comandas where id = p_comanda and status = 'aberta') then
    raise exception 'Comanda não está aberta';
  end if;
  insert into pdv_pagamentos (caixa_id, comanda_id, forma, valor, operador_id)
  values (c.id, p_comanda, p_forma, round(p_valor, 2), p_operador)
  returning id into v_id;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function public.pdv_pagamento_estornar(p_operador uuid, p_pagamento bigint, p_pin_gerente text, p_motivo text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c pdv_caixas; g pdv_operadores; pg pdv_pagamentos;
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  c := _pdv_caixa_aberto();
  select * into pg from pdv_pagamentos where id = p_pagamento;
  if pg.id is null or pg.estornado or pg.pedido_id is not null then raise exception 'Pagamento não pode ser estornado'; end if;
  g := _pdv_gerente_pin(p_pin_gerente);
  if g.id is null then
    perform _pdv_evento(c.id, p_operador, 'pin_gerente_incorreto', pg.valor, pg.comanda_id, null, jsonb_build_object('acao', 'estorno'));
    raise exception 'GERENTE: estorno precisa do PIN de um gerente';
  end if;
  update pdv_pagamentos set estornado = true, estornado_em = now(), estornado_por = g.id,
         motivo_estorno = nullif(trim(p_motivo), '') where id = pg.id;
  perform _pdv_evento(coalesce(c.id, pg.caixa_id), p_operador, 'pagamento_estornado', pg.valor, pg.comanda_id, null,
    jsonb_build_object('forma', pg.forma, 'motivo', p_motivo, 'caixa_original', pg.caixa_id), g.id);
  return jsonb_build_object('ok', true);
end $$;

-- Cancelar comanda: com itens ou pagamentos, só com gerente. Pagamentos
-- parciais são estornados (o dinheiro volta ao cliente).
create or replace function public.pdv_comanda_cancelar(p_operador uuid, p_comanda uuid, p_pin_gerente text, p_motivo text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c pdv_caixas; g pdv_operadores; cm pdv_comandas; v_pago numeric; v_itens numeric;
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  c := _pdv_caixa_aberto();
  select * into cm from pdv_comandas where id = p_comanda;
  if cm.id is null or cm.status <> 'aberta' then raise exception 'Comanda não está aberta'; end if;
  select coalesce(sum(valor), 0) into v_pago from pdv_pagamentos where comanda_id = p_comanda and pedido_id is null and not estornado;
  select coalesce(sum((i ->> 'qtd')::numeric * (i ->> 'pv')::numeric), 0) into v_itens from jsonb_array_elements(cm.itens) i;
  if jsonb_array_length(cm.itens) > 0 or v_pago > 0 then
    g := _pdv_gerente_pin(p_pin_gerente);
    if g.id is null then
      perform _pdv_evento(c.id, p_operador, 'pin_gerente_incorreto', v_itens, p_comanda, null, jsonb_build_object('acao', 'cancelar_comanda'));
      raise exception 'GERENTE: cancelar comanda com itens precisa do PIN de um gerente';
    end if;
  end if;
  update pdv_pagamentos set estornado = true, estornado_em = now(), estornado_por = g.id, motivo_estorno = 'comanda cancelada'
   where comanda_id = p_comanda and pedido_id is null and not estornado;
  update pdv_comandas set status = 'cancelada', fechada_em = now(), atualizado_em = now() where id = p_comanda;
  perform _pdv_evento(c.id, p_operador, 'comanda_cancelada', v_itens, p_comanda, null,
    jsonb_build_object('nome', cm.nome, 'itens', cm.itens, 'pago_estornado', v_pago, 'motivo', p_motivo), g.id);
  return jsonb_build_object('ok', true, 'estornado', v_pago);
end $$;

-- Itens removidos, gaveta limpa etc. (o PDV avisa; o banco só guarda).
create or replace function public.pdv_registrar_evento(p_operador uuid, p_tipo text, p_valor numeric, p_comanda uuid, p_detalhe jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  if p_tipo not in ('item_removido', 'qtd_reduzida', 'balcao_limpo', 'conta_impressa', 'venda_estoque_zerado', 'item_avulso') then
    raise exception 'Evento inválido';
  end if;
  perform _pdv_evento((_pdv_caixa_aberto()).id, p_operador, p_tipo, p_valor, p_comanda, null, p_detalhe);
end $$;

-- ---------- Venda ----------
-- p = { numero, caixa_id, operador_id, comanda_id?, cliente_nome, cliente_whatsapp?,
--       forma: dinheiro|pix|debito|credito, taxa, desconto, pin_gerente?, observacoes,
--       itens: [{ produto_id?, variacao_id?, nome, codigo?, qtd, preco }] }
drop function if exists public.pdv_finalizar_venda(jsonb);
create or replace function public.pdv_finalizar_venda(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $fn$
declare
  v_numero  text  := nullif(trim(p ->> 'numero'), '');
  v_itens   jsonb := coalesce(p -> 'itens', '[]'::jsonb);
  v_forma   text  := p ->> 'forma';
  v_comanda uuid  := nullif(p ->> 'comanda_id', '')::uuid;
  v_oper    uuid  := nullif(p ->> 'operador_id', '')::uuid;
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
  if v_forma not in ('dinheiro', 'pix', 'debito', 'credito') then raise exception 'Forma de pagamento inválida'; end if;
  if jsonb_typeof(v_itens) <> 'array' or jsonb_array_length(v_itens) = 0 then raise exception 'Venda sem itens'; end if;

  -- Totais recalculados aqui: o PDV não decide o valor da venda.
  select round(coalesce(sum((i ->> 'qtd')::integer * (i ->> 'preco')::numeric), 0), 2) into v_sub
    from jsonb_array_elements(v_itens) i where coalesce((i ->> 'qtd')::integer, 0) > 0;
  v_taxa := round(greatest(coalesce((p ->> 'taxa')::numeric, 0), 0), 2);
  v_desc := round(least(greatest(coalesce((p ->> 'desconto')::numeric, 0), 0), v_sub + v_taxa), 2);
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
                       tipo_entrega, observacoes, status, origem, caixa_id, operador_id, desconto_pdv, taxa_servico)
  values (v_numero, coalesce(nullif(trim(p ->> 'cliente_nome'), ''), 'Balcão'), v_whats, v_sub, 0, v_total,
          case when v_forma in ('debito', 'credito') then 'cartao' else v_forma end,
          'retirada', nullif(p ->> 'observacoes', ''), 'novo', 'pdv', c.id, v_oper, v_desc, v_taxa)
  returning id into v_id;

  insert into pedido_itens (pedido_id, produto_id, variacao_id, produto_nome, produto_codigo, quantidade, preco_unitario, subtotal)
  select v_id, nullif(i ->> 'produto_id', '')::bigint, nullif(i ->> 'variacao_id', '')::bigint,
         coalesce(nullif(i ->> 'nome', ''), 'Item'), nullif(i ->> 'codigo', ''),
         (i ->> 'qtd')::integer, round((i ->> 'preco')::numeric, 2),
         round((i ->> 'qtd')::integer * (i ->> 'preco')::numeric, 2)
    from jsonb_array_elements(v_itens) i where coalesce((i ->> 'qtd')::integer, 0) > 0;

  -- Dinheiro entra no caixa: parciais da comanda passam a ser desta venda,
  -- e o restante entra na forma escolhida agora.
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

-- ---------- Resumo / relatório de um caixa ----------
create or replace function public.pdv_caixa_resumo(p_caixa uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $fn$
declare c pdv_caixas; r jsonb;
begin
  select * into c from pdv_caixas where id = p_caixa;
  if c.id is null then return null; end if;
  if not (is_admin() or (is_pdv() and c.status = 'fechado')) then
    raise exception 'Sem permissão' using errcode = '42501';
  end if;

  with vendas as (
    select p.* from pedidos p where p.caixa_id = c.id and status_base(p.status) in ('pago', 'enviado', 'entregue')
  ), canceladas as (
    select p.* from pedidos p where p.caixa_id = c.id and status_base(p.status) = 'cancelado'
  ), pags as (
    select * from pdv_pagamentos where caixa_id = c.id and not estornado
  ), itens as (
    select it.* from pedido_itens it join vendas v on v.id = it.pedido_id
  )
  select jsonb_build_object(
    'caixa', jsonb_build_object('id', c.id, 'aberto_em', c.aberto_em, 'fechado_em', c.fechado_em, 'status', c.status,
       'fundo_troco', c.fundo_troco,
       'operador', (select nome from pdv_operadores where id = c.operador_id),
       'fechado_por', (select nome from pdv_operadores where id = c.fechado_por),
       'aprovado_por', (select nome from pdv_operadores where id = c.aprovado_por),
       'tentativas', c.tentativas, 'justificativa', c.justificativa, 'com_diferenca', c.com_diferenca),
    'vendas', jsonb_build_object(
       'qtd', (select count(*) from vendas),
       'total', (select coalesce(sum(total), 0) from vendas),
       'ticket_medio', (select coalesce(round(avg(total), 2), 0) from vendas),
       'descontos', (select coalesce(sum(desconto_pdv), 0) from vendas),
       'taxa_servico', (select coalesce(sum(taxa_servico), 0) from vendas),
       'itens', (select coalesce(sum(quantidade), 0) from itens),
       'avulsos', (select coalesce(sum(subtotal), 0) from itens where produto_id is null),
       'canceladas_qtd', (select count(*) from canceladas),
       'canceladas_valor', (select coalesce(sum(total), 0) from canceladas)),
    'formas', jsonb_build_object(
       'dinheiro', (select coalesce(sum(valor), 0) from pags where forma = 'dinheiro'),
       'pix',      (select coalesce(sum(valor), 0) from pags where forma = 'pix'),
       'debito',   (select coalesce(sum(valor), 0) from pags where forma = 'debito'),
       'credito',  (select coalesce(sum(valor), 0) from pags where forma = 'credito'),
       'parciais_em_aberto', (select coalesce(sum(valor), 0) from pags where pedido_id is null)),
    'movimentos', jsonb_build_object(
       'sangrias', (select coalesce(sum(valor), 0) from pdv_caixa_movimentos where caixa_id = c.id and tipo = 'sangria'),
       'suprimentos', (select coalesce(sum(valor), 0) from pdv_caixa_movimentos where caixa_id = c.id and tipo = 'suprimento'),
       'lista', (select coalesce(jsonb_agg(jsonb_build_object('tipo', m.tipo, 'valor', m.valor, 'motivo', m.motivo, 'quando', m.criado_em,
                  'operador', (select nome from pdv_operadores where id = m.operador_id),
                  'autorizado_por', (select nome from pdv_operadores where id = m.autorizado_por)) order by m.criado_em), '[]'::jsonb)
                 from pdv_caixa_movimentos m where m.caixa_id = c.id)),
    'conferencia', jsonb_build_object('esperado', c.esperado, 'contado', c.contado, 'diferenca', c.diferenca,
       'diferenca_total', c.diferenca_total),
    'alertas', (select jsonb_object_agg(tipo, jsonb_build_object('qtd', n, 'valor', v)) from (
       select tipo, count(*) n, coalesce(sum(valor), 0) v from pdv_eventos
        where caixa_id = c.id and tipo not in ('operador_entrou', 'caixa_aberto', 'conta_impressa')
        group by tipo) e),
    'top_produtos', (select coalesce(jsonb_agg(x order by x.valor desc), '[]'::jsonb) from (
       select produto_nome as nome, sum(quantidade) as qtd, sum(subtotal) as valor from itens
        group by produto_nome order by sum(subtotal) desc limit 15) x),
    'por_operador', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
       select o.nome, count(v.id) as vendas, coalesce(sum(v.total), 0) as total
         from vendas v join pdv_operadores o on o.id = v.operador_id group by o.nome order by 3 desc) x)
  ) into r;
  return r;
end;
$fn$;

-- ---------- Fechamento com conferência cega ----------
-- p_contado = { dinheiro, pix?, debito?, credito? }  (null = não conferido)
create or replace function public.pdv_caixa_fechar(p_operador uuid, p_pin text, p_contado jsonb,
  p_justificativa text default null, p_pin_gerente text default null)
returns jsonb language plpgsql security definer set search_path = public as $fn$
declare
  c pdv_caixas; o pdv_operadores; g pdv_operadores;
  v_tol numeric := pdv_cfg('pdv_tolerancia_caixa', 2);
  e_din numeric; e_pix numeric; e_deb numeric; e_cre numeric;
  v_esp jsonb; v_dif jsonb := '{}'::jsonb; v_cont jsonb := '{}'::jsonb;
  v_div boolean := false; v_tot numeric := 0; k text; v_e numeric; v_c numeric; v_tent integer;
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  o := _pdv_operador_pin(p_operador, p_pin);
  if o.id is null then
    perform _pdv_evento((_pdv_caixa_aberto()).id, p_operador, 'pin_incorreto', null);
    raise exception 'PIN incorreto';
  end if;
  select * into c from pdv_caixas where status = 'aberto' for update;
  if c.id is null then raise exception 'Nenhum caixa aberto'; end if;
  if p_contado is null or nullif(p_contado ->> 'dinheiro', '') is null then
    raise exception 'Conte o dinheiro da gaveta';
  end if;

  select coalesce(sum(valor) filter (where forma = 'dinheiro'), 0),
         coalesce(sum(valor) filter (where forma = 'pix'), 0),
         coalesce(sum(valor) filter (where forma = 'debito'), 0),
         coalesce(sum(valor) filter (where forma = 'credito'), 0)
    into e_din, e_pix, e_deb, e_cre
    from pdv_pagamentos where caixa_id = c.id and not estornado;
  e_din := c.fundo_troco + e_din
         + coalesce((select sum(valor) from pdv_caixa_movimentos where caixa_id = c.id and tipo = 'suprimento'), 0)
         - coalesce((select sum(valor) from pdv_caixa_movimentos where caixa_id = c.id and tipo = 'sangria'), 0);
  v_esp := jsonb_build_object('dinheiro', round(e_din, 2), 'pix', round(e_pix, 2), 'debito', round(e_deb, 2), 'credito', round(e_cre, 2));

  foreach k in array array['dinheiro', 'pix', 'debito', 'credito'] loop
    v_e := (v_esp ->> k)::numeric;
    v_c := nullif(p_contado ->> k, '')::numeric;
    if v_c is null then
      -- Não conferido: só aceitável se não houve movimento nessa forma.
      v_cont := v_cont || jsonb_build_object(k, null);
      if v_e > 0 then v_dif := v_dif || jsonb_build_object(k, 'nao_conferido'); end if;
      continue;
    end if;
    v_c := round(v_c, 2);
    v_cont := v_cont || jsonb_build_object(k, v_c);
    v_dif := v_dif || jsonb_build_object(k, round(v_c - v_e, 2));
    v_tot := v_tot + (v_c - v_e);
    if abs(v_c - v_e) > v_tol then v_div := true; end if;
  end loop;

  update pdv_caixas set tentativas = tentativas + 1 where id = c.id returning tentativas into v_tent;
  perform _pdv_evento(c.id, o.id, case when v_div then 'conferencia_divergente' else 'conferencia_ok' end, round(v_tot, 2), null, null,
    jsonb_build_object('tentativa', v_tent, 'contado', v_cont, 'esperado', v_esp));

  if v_div then
    if v_tent < 2 then
      -- Não revela quanto nem para que lado: reconte.
      return jsonb_build_object('ok', false, 'status', 'recontar');
    end if;
    g := _pdv_gerente_pin(p_pin_gerente);
    if coalesce(trim(p_justificativa), '') = '' or g.id is null then
      if coalesce(p_pin_gerente, '') <> '' and g.id is null then
        perform _pdv_evento(c.id, o.id, 'pin_gerente_incorreto', null, null, null, jsonb_build_object('acao', 'fechar_caixa'));
      end if;
      return jsonb_build_object('ok', false, 'status', 'precisa_gerente');
    end if;
  end if;

  update pdv_caixas
     set status = 'fechado', fechado_em = now(), fechado_por = o.id, contado = v_cont, esperado = v_esp,
         diferenca = v_dif, diferenca_total = round(v_tot, 2), com_diferenca = v_div or v_dif::text like '%nao_conferido%',
         justificativa = nullif(trim(p_justificativa), ''), aprovado_por = g.id
   where id = c.id;
  perform _pdv_evento(c.id, o.id, 'caixa_fechado', round(v_tot, 2), null, null, null, g.id);
  update pdv_caixas set resumo = pdv_caixa_resumo(c.id) where id = c.id;
  return jsonb_build_object('ok', true, 'status', 'fechado', 'caixa_id', c.id, 'resumo', (select resumo from pdv_caixas where id = c.id));
end;
$fn$;

-- ---------- Relatório de vendas por período (retaguarda) ----------
create or replace function public.vendas_relatorio(p_de date, p_ate date)
returns jsonb language plpgsql stable security definer set search_path = public as $fn$
declare r jsonb;
begin
  if not is_admin() then raise exception 'Sem permissão' using errcode = '42501'; end if;
  with ped as (
    select p.*, (p.origem = 'pdv' or p.numero like 'PDV%') as loja
      from pedidos p
     where status_base(p.status) in ('pago', 'enviado', 'entregue')
       and (p.criado_em at time zone 'America/Sao_Paulo')::date between p_de and p_ate
  ), it as (
    select i.*, ped.loja, coalesce(c.nome, 'Sem categoria') as categoria
      from pedido_itens i join ped on ped.id = i.pedido_id
      left join produtos pr on pr.id = i.produto_id
      left join categorias c on c.id = pr.categoria_id
  ), formas as (
    -- Loja: forma real de cada pagamento. Site: forma do pedido.
    select pg.forma, sum(pg.valor) as valor
      from pdv_pagamentos pg join ped on ped.id = pg.pedido_id
     where not pg.estornado group by pg.forma
    union all
    select 'loja_sem_detalhe:' || coalesce(ped.forma_pagamento, '?'), sum(ped.total) from ped
     where ped.loja and not exists (select 1 from pdv_pagamentos pg where pg.pedido_id = ped.id)
     group by ped.forma_pagamento
    union all
    select 'site_' || coalesce(ped.forma_pagamento, '?'), sum(ped.total) from ped where not ped.loja group by ped.forma_pagamento
  )
  select jsonb_build_object(
    'periodo', jsonb_build_object('de', p_de, 'ate', p_ate),
    'total', (select coalesce(sum(total), 0) from ped),
    'loja', jsonb_build_object('total', (select coalesce(sum(total), 0) from ped where loja),
                               'qtd', (select count(*) from ped where loja),
                               'ticket', (select coalesce(round(avg(total), 2), 0) from ped where loja),
                               'descontos', (select coalesce(sum(desconto_pdv), 0) from ped where loja)),
    'site', jsonb_build_object('total', (select coalesce(sum(total), 0) from ped where not loja),
                               'qtd', (select count(*) from ped where not loja),
                               'ticket', (select coalesce(round(avg(total), 2), 0) from ped where not loja)),
    'formas', (select coalesce(jsonb_object_agg(forma, valor), '{}'::jsonb) from formas),
    'categorias', (select coalesce(jsonb_agg(x order by x.valor desc), '[]'::jsonb) from (
        select categoria, sum(quantidade) qtd, sum(subtotal) valor,
               sum(subtotal) filter (where loja) loja, sum(subtotal) filter (where not loja) site
          from it group by categoria) x),
    'mais_vendidos', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
        select produto_nome nome, sum(quantidade) qtd, sum(subtotal) valor from it
         group by produto_nome order by sum(quantidade) desc, sum(subtotal) desc limit 20) x),
    'por_dia', (select coalesce(jsonb_agg(x order by x.dia), '[]'::jsonb) from (
        select (criado_em at time zone 'America/Sao_Paulo')::date dia,
               sum(total) filter (where loja) loja, sum(total) filter (where not loja) site, count(*) qtd
          from ped group by 1) x),
    'por_hora', (select coalesce(jsonb_agg(x order by x.hora), '[]'::jsonb) from (
        select extract(hour from criado_em at time zone 'America/Sao_Paulo')::int hora, count(*) qtd, sum(total) valor
          from ped where loja group by 1) x),
    'caixas', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'aberto_em', aberto_em, 'com_diferenca', com_diferenca,
                 'diferenca_total', diferenca_total)), '[]'::jsonb)
                 from pdv_caixas where (aberto_em at time zone 'America/Sao_Paulo')::date between p_de and p_ate)
  ) into r;
  return r;
end;
$fn$;

do $$
declare f text;
begin
  foreach f in array array[
    'pdv_operador_salvar(uuid,text,text,text,boolean)', 'pdv_operadores_listar()', 'pdv_entrar(uuid,text)',
    'pdv_caixa_atual()', 'pdv_caixa_abrir(uuid,text,numeric)', 'pdv_caixa_movimento(uuid,text,numeric,text,text)',
    'pdv_pagamento_parcial(uuid,uuid,text,numeric)', 'pdv_pagamento_estornar(uuid,bigint,text,text)',
    'pdv_comanda_cancelar(uuid,uuid,text,text)', 'pdv_registrar_evento(uuid,text,numeric,uuid,jsonb)',
    'pdv_finalizar_venda(jsonb)', 'pdv_caixa_resumo(uuid)', 'pdv_caixa_fechar(uuid,text,jsonb,text,text)',
    'vendas_relatorio(date,date)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
end $$;

-- O PDV não grava mais o status da comanda direto: só pelas funções.
-- (Ele continua salvando itens/nome da comanda aberta.)
drop policy if exists pdv_comandas_operador on public.pdv_comandas;
drop policy if exists pdv_comandas_leitura on public.pdv_comandas;
drop policy if exists pdv_comandas_criar on public.pdv_comandas;
drop policy if exists pdv_comandas_editar on public.pdv_comandas;
create policy pdv_comandas_leitura on public.pdv_comandas for select to authenticated using (public.is_pdv());
create policy pdv_comandas_criar on public.pdv_comandas for insert to authenticated
  with check (public.is_pdv() and status = 'aberta');
create policy pdv_comandas_editar on public.pdv_comandas for update to authenticated
  using (public.is_pdv() and status = 'aberta') with check (public.is_pdv() and status = 'aberta');
revoke delete on public.pdv_comandas from authenticated;
