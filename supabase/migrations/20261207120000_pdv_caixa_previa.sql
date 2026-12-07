-- Prévia do fechamento: quanto o sistema registrou em cada forma.
--
-- O dono pediu para o fechamento mostrar, embaixo de cada campo, quanto
-- entrou pelo sistema (como no Tray), e o campo servir para CONFERIR.
-- Assim, se não bate, dá para achar na hora a venda esquecida.
--
-- Para não abrir mão da proteção da gaveta:
--   * gerente vê tudo, inclusive o dinheiro que deveria estar na gaveta;
--   * operador vê Pix, débito e crédito (conferidos contra a maquininha e o
--     banco, não dá para "ajustar" na mão), mas o dinheiro continua às cegas.
-- A regra de diferença no fechamento continua a mesma (recontar → gerente).
create or replace function public.pdv_caixa_previa(p_operador uuid, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $fn$
declare
  o pdv_operadores; c pdv_caixas;
  e_din numeric; e_pix numeric; e_deb numeric; e_cre numeric; v_sup numeric; v_san numeric;
  r jsonb;
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  o := _pdv_operador_pin(p_operador, p_pin);
  c := _pdv_caixa_aberto();
  if o.id is null then
    perform _pdv_evento(c.id, p_operador, 'pin_incorreto', null);
    raise exception 'PIN incorreto';
  end if;
  if c.id is null then raise exception 'Nenhum caixa aberto'; end if;

  select coalesce(sum(valor) filter (where forma = 'dinheiro'), 0),
         coalesce(sum(valor) filter (where forma = 'pix'), 0),
         coalesce(sum(valor) filter (where forma = 'debito'), 0),
         coalesce(sum(valor) filter (where forma = 'credito'), 0)
    into e_din, e_pix, e_deb, e_cre
    from pdv_pagamentos where caixa_id = c.id and not estornado;
  select coalesce(sum(valor) filter (where tipo = 'suprimento'), 0),
         coalesce(sum(valor) filter (where tipo = 'sangria'), 0)
    into v_sup, v_san
    from pdv_caixa_movimentos where caixa_id = c.id;

  r := jsonb_build_object('gerente', o.nivel = 'gerente', 'aberto_em', c.aberto_em,
         'pix', e_pix, 'debito', e_deb, 'credito', e_cre);
  if o.nivel = 'gerente' then
    r := r || jsonb_build_object('fundo', c.fundo_troco, 'vendas_dinheiro', e_din,
           'suprimentos', v_sup, 'sangrias', v_san,
           'dinheiro', round(c.fundo_troco + e_din + v_sup - v_san, 2));
  end if;
  return r;
end;
$fn$;
revoke all on function public.pdv_caixa_previa(uuid, text) from public, anon;
grant execute on function public.pdv_caixa_previa(uuid, text) to authenticated;
