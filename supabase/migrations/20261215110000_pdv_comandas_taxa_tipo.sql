alter table public.pdv_comandas add column if not exists taxa_tipo text not null default 'percent' check (taxa_tipo in ('percent','valor'));
