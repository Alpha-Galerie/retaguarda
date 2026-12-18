-- =====================================================================
-- Integração iFood (Merchant API) — base
--
-- A função de borda "ifood" fala com a API do iFood usando os segredos
-- IFOOD_CLIENT_ID / IFOOD_CLIENT_SECRET (Edge Functions → Secrets).
-- Ela é chamada pelo próprio banco (pg_net) com um gatilho guardado em
-- ifood_privado, tabela que ninguém lê pela API (RLS sem política).
--
--   ifood_merchants : lojas que o aplicativo enxerga (teste e, depois, a real)
--   ifood_eventos   : registro de cada chamada (sucesso/erro), para conferir
-- =====================================================================

create table if not exists public.ifood_privado (
  chave text primary key,
  valor text not null
);
alter table public.ifood_privado enable row level security;
revoke all on public.ifood_privado from anon, authenticated;

insert into public.ifood_privado (chave, valor)
select 'gatilho', encode(extensions.gen_random_bytes(24), 'hex')
where not exists (select 1 from public.ifood_privado where chave = 'gatilho');

create table if not exists public.ifood_merchants (
  id            text primary key,
  nome          text,
  dados         jsonb,
  ativo         boolean not null default false,  -- loja usada pela integração
  atualizado_em timestamptz not null default now()
);
alter table public.ifood_merchants enable row level security;
drop policy if exists ifood_merchants_admin on public.ifood_merchants;
create policy ifood_merchants_admin on public.ifood_merchants
  for select to authenticated using (public.is_admin());
revoke all on public.ifood_merchants from anon;
revoke insert, update, delete, truncate on public.ifood_merchants from authenticated;

create table if not exists public.ifood_eventos (
  id        bigint generated always as identity primary key,
  criado_em timestamptz not null default now(),
  acao      text not null,
  ok        boolean not null,
  detalhe   jsonb
);
create index if not exists idx_ifood_eventos_data on public.ifood_eventos (criado_em desc);
alter table public.ifood_eventos enable row level security;
drop policy if exists ifood_eventos_admin on public.ifood_eventos;
create policy ifood_eventos_admin on public.ifood_eventos
  for select to authenticated using (public.is_admin());
revoke all on public.ifood_eventos from anon;
revoke insert, update, delete, truncate on public.ifood_eventos from authenticated;

-- Dispara uma ação na função "ifood" (só admin ou o próprio banco).
create or replace function public.ifood_chamar(p_acao text, p_dados jsonb default '{}'::jsonb)
returns bigint language plpgsql security definer set search_path = public, extensions as $$
declare v_req bigint;
begin
  -- security definer: current_user é sempre o dono; quem chamou é session_user.
  if session_user not in ('postgres', 'supabase_admin') and not is_admin() then
    raise exception 'Sem permissão' using errcode = '42501';
  end if;
  select net.http_post(
    url     := 'https://wxkwkfkidigeuupaajre.supabase.co/functions/v1/ifood',
    headers := jsonb_build_object('Content-Type', 'application/json',
                 'x-ifood-gatilho', (select valor from ifood_privado where chave = 'gatilho')),
    body    := jsonb_build_object('acao', p_acao, 'dados', coalesce(p_dados, '{}'::jsonb)),
    timeout_milliseconds := 30000
  ) into v_req;
  return v_req;
end $$;
revoke all on function public.ifood_chamar(text, jsonb) from public, anon;
grant execute on function public.ifood_chamar(text, jsonb) to authenticated;
