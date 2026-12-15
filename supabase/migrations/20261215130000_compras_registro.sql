-- Registro das compras (notas e listas que o dono manda): referência de custo.
-- Sem leitura anônima: custo não aparece no site.
create table if not exists public.compras (
  id bigserial primary key,
  data date not null,
  fornecedor text,
  documento text,
  forma_pagamento text,
  total numeric(12,2),
  observacao text,
  criado_em timestamptz not null default now()
);
create table if not exists public.compra_itens (
  id bigserial primary key,
  compra_id bigint not null references public.compras(id) on delete cascade,
  produto_id bigint references public.produtos(id) on delete set null,
  descricao text not null,
  quantidade numeric(12,3) not null,
  custo_unit numeric(12,4) not null,
  total numeric(12,2) generated always as (round(quantidade * custo_unit, 2)) stored,
  destino text not null default 'venda' check (destino in ('venda','consumo')),
  observacao text
);
create index if not exists compra_itens_produto on public.compra_itens(produto_id);
alter table public.compras enable row level security;
alter table public.compra_itens enable row level security;
drop policy if exists compras_auth_read on public.compras;
create policy compras_auth_read on public.compras for select to authenticated using (true);
drop policy if exists compra_itens_auth_read on public.compra_itens;
create policy compra_itens_auth_read on public.compra_itens for select to authenticated using (true);

-- Último custo conhecido de cada produto e o preço pela regra (custo × 2 + 10%, para cima).
create or replace view public.produtos_ultimo_custo with (security_invoker = true) as
select distinct on (i.produto_id) i.produto_id, p.nome, p.preco, i.custo_unit, c.data, c.fornecedor,
       ceil(i.custo_unit * 2.2) as preco_regra
  from compra_itens i join compras c on c.id = i.compra_id join produtos p on p.id = i.produto_id
 where i.produto_id is not null and i.destino = 'venda'
 order by i.produto_id, c.data desc, i.id desc;
