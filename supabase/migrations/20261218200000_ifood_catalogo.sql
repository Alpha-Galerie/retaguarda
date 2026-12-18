-- Integração iFood — mapa do catálogo.
-- Cada produto do sistema vira um item no iFood (ids gerados aqui e
-- guardados, para os próximos envios atualizarem em vez de duplicar).

create table if not exists public.ifood_categorias (
  merchant_id  text not null,
  nome         text not null,
  categoria_id text not null,
  primary key (merchant_id, nome)
);

create table if not exists public.ifood_itens (
  merchant_id   text   not null,
  produto_id    bigint not null references public.produtos(id) on delete cascade,
  item_id       uuid   not null default gen_random_uuid(),
  product_uuid  uuid   not null default gen_random_uuid(),
  categoria     text,
  enviado_em    timestamptz,
  preco_enviado numeric(10,2),
  estoque_enviado integer,
  erro          text,
  primary key (merchant_id, produto_id)
);

alter table public.ifood_categorias enable row level security;
alter table public.ifood_itens enable row level security;
drop policy if exists ifood_categorias_admin on public.ifood_categorias;
create policy ifood_categorias_admin on public.ifood_categorias for select to authenticated using (public.is_admin());
drop policy if exists ifood_itens_admin on public.ifood_itens;
create policy ifood_itens_admin on public.ifood_itens for select to authenticated using (public.is_admin());
revoke all on public.ifood_categorias, public.ifood_itens from anon;
revoke insert, update, delete, truncate on public.ifood_categorias, public.ifood_itens from authenticated;

-- Categoria do iFood a partir da subcategoria do sistema.
create or replace function public.ifood_categoria_de(p_sub text)
returns text language sql immutable as $$
  select case
    when p_sub ilike 'energ%' then 'Energéticos'
    when p_sub = 'Laricas' then 'Doces e Salgadinhos'
    when p_sub = 'Alimentos' then 'Mercearia'
    when p_sub = 'Destilados' then 'Destilados'
    else coalesce(nullif(trim(p_sub), ''), 'Outros')
  end;
$$;
