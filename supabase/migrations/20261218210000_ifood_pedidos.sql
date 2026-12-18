-- Integração iFood — pedidos caindo no PDV.
--
-- Fluxo:
--   1. pg_cron chama ifood_chamar('polling') a cada 30 s. A função ifood
--      lê os eventos do iFood, grava/atualiza public.ifood_pedidos e
--      confirma o recebimento dos eventos (isso também mantém a loja
--      aberta no app).
--   2. O PDV mostra os pedidos novos (com som). "Aceitar" lança a venda
--      (forma ifood, baixa o estoque, fora da gaveta) e confirma no iFood.
--   3. "Pronto p/ retirada" / "Saiu p/ entrega" / "Cancelar" vão para o
--      iFood pela mesma função. Pedido cancelado no iFood cancela a venda
--      e devolve o estoque.

create extension if not exists pg_cron;

create table if not exists public.ifood_pedidos (
  order_id       text primary key,
  merchant_id    text,
  display_id     text,
  status         text not null default 'PLACED',
  tipo           text,              -- DELIVERY | TAKEOUT
  entrega_por    text,              -- IFOOD | MERCHANT
  cliente        text,
  total          numeric(12,2),
  dados          jsonb,             -- pedido completo do iFood
  motivos_cancel jsonb,             -- motivos aceitos pelo iFood
  pedido_id      bigint references public.pedidos(id),
  acao_em_curso  text,
  erro           text,
  criado_em      timestamptz not null default now(),
  atualizado_em  timestamptz not null default now()
);
create index if not exists ifood_pedidos_recentes on public.ifood_pedidos (criado_em desc);

alter table public.ifood_pedidos enable row level security;
drop policy if exists ifood_pedidos_ler on public.ifood_pedidos;
create policy ifood_pedidos_ler on public.ifood_pedidos for select to authenticated
  using (public.is_pdv() or public.is_admin());
revoke all on public.ifood_pedidos from anon;
revoke insert, update, delete, truncate on public.ifood_pedidos from authenticated;

-- Chamada interna à função ifood (sem checagem; só outras funções usam).
create or replace function public._ifood_post(p_acao text, p_dados jsonb default '{}'::jsonb)
returns bigint language plpgsql security definer set search_path = public, extensions as $$
declare v_req bigint;
begin
  select net.http_post(
    url     := 'https://wxkwkfkidigeuupaajre.supabase.co/functions/v1/ifood',
    headers := jsonb_build_object('Content-Type', 'application/json',
                 'x-ifood-gatilho', (select valor from ifood_privado where chave = 'gatilho')),
    body    := jsonb_build_object('acao', p_acao, 'dados', coalesce(p_dados, '{}'::jsonb)),
    timeout_milliseconds := 30000
  ) into v_req;
  return v_req;
end $$;
revoke all on function public._ifood_post(text, jsonb) from public, anon, authenticated;

create or replace function public.ifood_chamar(p_acao text, p_dados jsonb default '{}'::jsonb)
returns bigint language plpgsql security definer set search_path = public, extensions as $$
begin
  -- security definer: current_user é sempre o dono; quem chamou é session_user.
  if session_user not in ('postgres', 'supabase_admin') and not is_admin() then
    raise exception 'Sem permissão' using errcode = '42501';
  end if;
  return _ifood_post(p_acao, p_dados);
end $$;
revoke all on function public.ifood_chamar(text, jsonb) from public, anon;
grant execute on function public.ifood_chamar(text, jsonb) to authenticated;

-- PDV aceita o pedido: lança a venda e confirma no iFood.
-- p = { numero, caixa_id, operador_id }
create or replace function public.ifood_pedido_aceitar(p_order text, p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  r ifood_pedidos;
  v_itens jsonb;
  v_venda jsonb;
begin
  if not is_pdv() then raise exception 'Sem permissão' using errcode = '42501'; end if;
  select * into r from ifood_pedidos where order_id = p_order for update;
  if not found then raise exception 'Pedido iFood não encontrado'; end if;
  if r.pedido_id is not null then raise exception 'Este pedido já foi aceito'; end if;
  if r.status <> 'PLACED' then raise exception 'Pedido iFood está %, não dá para aceitar', r.status; end if;

  select jsonb_agg(jsonb_build_object(
           'produto_id', pr.id,
           'nome', coalesce(i ->> 'name', 'Item iFood'),
           'codigo', i ->> 'externalCode',
           'qtd', greatest(coalesce((i ->> 'quantity')::numeric, 1), 1)::integer,
           'preco', round(coalesce((i ->> 'totalPrice')::numeric, (i ->> 'price')::numeric, 0)
                          / greatest(coalesce((i ->> 'quantity')::numeric, 1), 1), 2)))
    into v_itens
    from jsonb_array_elements(coalesce(r.dados -> 'items', '[]'::jsonb)) i
    left join produtos pr on pr.id = case when (i ->> 'externalCode') ~ '^\d{1,15}$' then (i ->> 'externalCode')::bigint end;

  v_venda := pdv_finalizar_venda(jsonb_build_object(
    'numero', p ->> 'numero',
    'caixa_id', p ->> 'caixa_id',
    'operador_id', p ->> 'operador_id',
    'forma', 'ifood',
    'ifood_codigo', r.display_id || ' · ' || left(r.order_id, 8),
    'cliente_nome', coalesce(r.cliente, 'iFood'),
    'observacoes', 'iFood #' || r.display_id || ' · ' ||
                   case when r.tipo = 'TAKEOUT' then 'retirada na loja'
                        when r.entrega_por = 'MERCHANT' then 'entrega própria' else 'entrega iFood' end,
    'itens', coalesce(v_itens, '[]'::jsonb)));

  update ifood_pedidos set pedido_id = (v_venda ->> 'id')::bigint, acao_em_curso = 'confirm', erro = null,
         atualizado_em = now() where order_id = p_order;
  perform _ifood_post('pedido', jsonb_build_object('order_id', p_order, 'acao', 'confirm'));
  return v_venda;
end $$;
revoke all on function public.ifood_pedido_aceitar(text, jsonb) from public, anon;
grant execute on function public.ifood_pedido_aceitar(text, jsonb) to authenticated;

-- Demais ações do PDV: readyToPickup, dispatch, requestCancellation, confirm (reenvio).
create or replace function public.ifood_pedido_acao(p_order text, p_acao text, p_motivo text default null)
returns void language plpgsql security definer set search_path = public as $$
declare r ifood_pedidos; v_desc text;
begin
  if not (is_pdv() or is_admin()) then raise exception 'Sem permissão' using errcode = '42501'; end if;
  if p_acao not in ('confirm', 'readyToPickup', 'dispatch', 'requestCancellation') then
    raise exception 'Ação inválida';
  end if;
  select * into r from ifood_pedidos where order_id = p_order for update;
  if not found then raise exception 'Pedido iFood não encontrado'; end if;
  if r.status in ('CONCLUDED', 'CANCELLED') then raise exception 'Pedido já está encerrado no iFood'; end if;
  if p_acao = 'requestCancellation' then
    if coalesce(p_motivo, '') = '' then raise exception 'Escolha o motivo do cancelamento'; end if;
    select m ->> 'description' into v_desc from jsonb_array_elements(coalesce(r.motivos_cancel, '[]'::jsonb)) m
     where m ->> 'cancelCodeId' = p_motivo;
  end if;
  update ifood_pedidos set acao_em_curso = p_acao, erro = null, atualizado_em = now() where order_id = p_order;
  perform _ifood_post('pedido', jsonb_build_object('order_id', p_order, 'acao', p_acao,
                      'motivo', p_motivo, 'motivo_texto', coalesce(v_desc, 'Cancelado pela loja')));
end $$;
revoke all on function public.ifood_pedido_acao(text, text, text) from public, anon;
grant execute on function public.ifood_pedido_acao(text, text, text) to authenticated;

-- Pedido cancelado no iFood: cancela a venda (o estoque volta pelo gatilho
-- de pedidos) e estorna o pagamento iFood dela.
create or replace function public._ifood_pedido_cancelado()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if NEW.status = 'CANCELLED' and OLD.status is distinct from 'CANCELLED' and NEW.pedido_id is not null then
    update pedidos set status = 'cancelado' where id = NEW.pedido_id and status_base(status) <> 'cancelado';
    update pdv_pagamentos set estornado = true, estornado_em = now() where pedido_id = NEW.pedido_id and not estornado;
  end if;
  return NEW;
end $$;
drop trigger if exists trg_ifood_pedido_cancelado on public.ifood_pedidos;
create trigger trg_ifood_pedido_cancelado after update of status on public.ifood_pedidos
  for each row execute function public._ifood_pedido_cancelado();

-- Busca de eventos a cada 30 segundos.
select cron.unschedule(jobid) from cron.job where jobname = 'ifood-polling';
select cron.schedule('ifood-polling', '30 seconds', $$select public.ifood_chamar('polling')$$);
