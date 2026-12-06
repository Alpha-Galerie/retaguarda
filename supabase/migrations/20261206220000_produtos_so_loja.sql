-- Produto vendido só na loja (PDV): não aparece no site.
-- Ex.: sanduíche natural, perecíveis, doses. O site usa a chave anônima;
-- o PDV e a retaguarda entram logados, então a regra é por papel.
-- (Aplicada no banco em 2026-12-06.)
alter table public.produtos add column if not exists so_loja boolean not null default false;
comment on column public.produtos.so_loja is 'Vendido só na loja (PDV): não aparece no site.';

drop policy if exists produtos_public_read on public.produtos;
drop policy if exists produtos_site_read on public.produtos;
drop policy if exists produtos_auth_read on public.produtos;
create policy produtos_site_read on public.produtos
  for select to anon using (not so_loja);
create policy produtos_auth_read on public.produtos
  for select to authenticated using (true);
