-- Ficha técnica: produto composto (ex.: copão = 1 dose + 1 lata).
-- Vender o composto baixa os componentes; o estoque do composto é sempre
-- quantos dá para montar com o que tem dos componentes.

create table if not exists public.produto_composicao (
  produto_id    bigint not null references public.produtos(id) on delete cascade,
  componente_id bigint not null references public.produtos(id) on delete restrict,
  quantidade    integer not null default 1 check (quantidade > 0),
  primary key (produto_id, componente_id),
  check (produto_id <> componente_id)
);
alter table public.produto_composicao enable row level security;
drop policy if exists produto_composicao_auth_read on public.produto_composicao;
create policy produto_composicao_auth_read on public.produto_composicao
  for select to authenticated using (true);

-- Recalcula o estoque dos compostos que usam o componente que mudou.
create or replace function public.produtos_sincronizar_compostos()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare
  v_motivo text := current_setting('app.estoque_motivo', true);
  v_obs    text := current_setting('app.estoque_obs', true);
begin
  if NEW.estoque is not distinct from OLD.estoque then return NEW; end if;
  if not exists (select 1 from produto_composicao where componente_id = NEW.id) then return NEW; end if;
  perform set_config('app.estoque_motivo', 'composicao', true);
  perform set_config('app.estoque_obs', 'acompanha o estoque de ' || NEW.nome, true);
  update produtos p set estoque = c.pode
    from (select pc.produto_id, min(floor(coalesce(x.estoque,0)::numeric / pc.quantidade))::integer as pode
            from produto_composicao pc join produtos x on x.id = pc.componente_id
           where pc.produto_id in (select produto_id from produto_composicao where componente_id = NEW.id)
           group by pc.produto_id) c
   where p.id = c.produto_id and p.estoque is distinct from c.pode;
  perform set_config('app.estoque_motivo', coalesce(v_motivo, ''), true);
  perform set_config('app.estoque_obs', coalesce(v_obs, ''), true);
  return NEW;
end $$;

drop trigger if exists trg_produtos_compostos on public.produtos;
create trigger trg_produtos_compostos after update of estoque on public.produtos
  for each row when (pg_trigger_depth() < 3) execute function public.produtos_sincronizar_compostos();

-- Baixa/estorno de estoque do pedido: agora também baixa os componentes.
create or replace function public.pedidos_movimentar_estoque()
 returns trigger language plpgsql security definer set search_path to 'public' as $function$
declare
  c_pagos      constant text[] := array['pago', 'enviado', 'entregue'];
  c_cancelados constant text[] := array['cancelado', 'recusado', 'reembolsado'];
  v_e_pago      boolean := coalesce(status_base(NEW.status) = any (c_pagos), false);
  v_e_cancelado boolean := coalesce(status_base(NEW.status) = any (c_cancelados), false);
  v_sinal integer;
begin
  if NEW.status is not distinct from OLD.status then
    return NEW;
  end if;
  if v_e_pago and not NEW.estoque_baixado then
    v_sinal := -1;
  elsif v_e_cancelado and NEW.estoque_baixado then
    v_sinal := 1;
  else
    return NEW;
  end if;

  begin
    perform set_config('app.estoque_motivo', case when v_sinal = -1 then 'venda' else 'estorno' end, true);
    perform set_config('app.estoque_origem', coalesce(NEW.origem, 'site'), true);
    perform set_config('app.estoque_pedido', NEW.id::text, true);
    perform set_config('app.estoque_obs', NEW.numero, true);

    update variacoes v
       set estoque = v.estoque + v_sinal * i.qtd
      from (select variacao_id, sum(quantidade)::integer as qtd from pedido_itens
             where pedido_id = NEW.id and variacao_id is not null group by variacao_id) i
     where v.id = i.variacao_id;

    update produtos p
       set estoque = p.estoque + v_sinal * i.qtd
      from (select produto_id, sum(quantidade)::integer as qtd from pedido_itens
             where pedido_id = NEW.id and variacao_id is null and produto_id is not null group by produto_id) i
     where p.id = i.produto_id and p.estoque is not null;

    -- Componentes dos compostos vendidos (copão → dose + lata).
    perform set_config('app.estoque_motivo', case when v_sinal = -1 then 'composicao' else 'estorno' end, true);
    perform set_config('app.estoque_obs', NEW.numero || ' · componente de produto composto', true);
    update produtos p
       set estoque = p.estoque + v_sinal * i.qtd
      from (select pc.componente_id, sum(pi.quantidade * pc.quantidade)::integer as qtd
              from pedido_itens pi join produto_composicao pc on pc.produto_id = pi.produto_id
             where pi.pedido_id = NEW.id and pi.variacao_id is null
             group by pc.componente_id) i
     where p.id = i.componente_id and p.estoque is not null;

    NEW.estoque_baixado := (v_sinal = -1);
  exception when others then
    raise warning 'estoque: pedido % (% para %) nao movimentado: % [%]',
      NEW.id, OLD.status, NEW.status, sqlerrm, sqlstate;
  end;

  perform set_config('app.estoque_motivo', '', true);
  perform set_config('app.estoque_origem', '', true);
  perform set_config('app.estoque_pedido', '', true);
  perform set_config('app.estoque_obs', '', true);
  return NEW;
end;
$function$;
