-- Pagamentos parciais de comanda: a tabela pdv_pagamentos é a fonte da verdade.
-- O PDV mostra a lista a partir de pdv_comandas.pagamentos (JSON). Uma
-- sincronização fora de hora apagava o pagamento recém-feito da tela, o
-- operador registrava de novo e o servidor gravava várias vezes (ex.: Pix de
-- R$ 35 gravado 8x na comanda do Bruno, 19/12).
-- Agora o JSON de toda comanda aberta é refeito pelo banco a partir de
-- pdv_pagamentos, a cada pagamento/estorno e a cada gravação da comanda.

create or replace function _pdv_comanda_pagamentos_json(p_comanda uuid)
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', id, 'forma', forma, 'valor', valor,
           'ts', (extract(epoch from criado_em) * 1000)::bigint) order by id), '[]'::jsonb)
    from pdv_pagamentos
   where comanda_id = p_comanda and pedido_id is null and not estornado;
$$;

-- Gravação da comanda pelo PDV (upsert): nunca deixa o navegador sobrescrever
-- a lista de pagamentos com uma cópia velha.
create or replace function _pdv_comandas_pagamentos_trg()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if new.status = 'aberta' then
    new.pagamentos := _pdv_comanda_pagamentos_json(new.id);
  end if;
  return new;
end $$;

drop trigger if exists pdv_comandas_pagamentos on pdv_comandas;
create trigger pdv_comandas_pagamentos before insert or update on pdv_comandas
  for each row execute function _pdv_comandas_pagamentos_trg();

-- Pagamento novo ou estornado: atualiza a comanda aberta na hora.
create or replace function _pdv_pagamentos_comanda_trg()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if new.comanda_id is not null then
    update pdv_comandas set atualizado_em = now()
     where id = new.comanda_id and status = 'aberta';
  end if;
  return null;
end $$;

drop trigger if exists pdv_pagamentos_comanda on pdv_pagamentos;
create trigger pdv_pagamentos_comanda after insert or update on pdv_pagamentos
  for each row execute function _pdv_pagamentos_comanda_trg();

-- Acerta as comandas abertas agora.
update pdv_comandas set atualizado_em = atualizado_em where status = 'aberta';
