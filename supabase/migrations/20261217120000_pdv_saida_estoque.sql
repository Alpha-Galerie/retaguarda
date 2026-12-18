-- Saída de produto SEM venda, feita no PDV: pagamento/abatimento a fornecedor,
-- consumo da loja, perda/quebra/vencido ou brinde. Baixa o estoque (o gatilho
-- registra em estoque_movimentos com motivo 'saida'), exige PIN de gerente e
-- fica nos eventos do caixa para o relatório antifraude.
create or replace function public.pdv_saida_estoque(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  c pdv_caixas; g pdv_operadores;
  v_op uuid := nullif(p ->> 'operador_id', '')::uuid;
  v_motivo text := p ->> 'motivo';
  v_obs text := nullif(trim(coalesce(p ->> 'observacao', '')), '');
  v_rot text;
  v_item jsonb; v_prod bigint; v_var bigint; v_qtd integer;
  v_valor numeric := 0; v_n integer := 0;
  v_lista jsonb := '[]'::jsonb;
begin
  if not is_pdv() then raise exception 'Sem acesso ao PDV' using errcode = '42501'; end if;
  c := _pdv_caixa_aberto();
  if c.id is null then raise exception 'CAIXA: nenhum caixa aberto'; end if;
  v_rot := case v_motivo
    when 'fornecedor' then 'Pagamento/abatimento a fornecedor'
    when 'consumo' then 'Consumo da loja'
    when 'perda' then 'Perda / quebra / vencido'
    when 'brinde' then 'Brinde / cortesia'
  end;
  if v_rot is null then raise exception 'Motivo inválido'; end if;
  if v_obs is null then raise exception 'Escreva o detalhe (ex.: abatido da compra de cigarro)'; end if;

  g := _pdv_gerente_pin(p ->> 'pin_gerente');
  if g.id is null then
    perform _pdv_evento(c.id, v_op, 'pin_gerente_incorreto', null, null, null, jsonb_build_object('acao', 'saida_estoque'));
    raise exception 'GERENTE: saída de produto sem venda precisa do PIN de um gerente';
  end if;

  perform set_config('app.estoque_motivo', 'saida', true);
  perform set_config('app.estoque_origem', 'pdv', true);
  perform set_config('app.estoque_obs', v_rot || ': ' || v_obs, true);

  for v_item in select * from jsonb_array_elements(coalesce(p -> 'itens', '[]'::jsonb)) loop
    v_prod := nullif(v_item ->> 'produto_id', '')::bigint;
    v_var  := nullif(v_item ->> 'variacao_id', '')::bigint;
    v_qtd  := greatest(coalesce((v_item ->> 'qtd')::integer, 0), 0);
    continue when v_qtd = 0 or v_prod is null;

    if v_var is not null then
      update variacoes set estoque = estoque - v_qtd where id = v_var;
    elsif exists (select 1 from produto_composicao where produto_id = v_prod) then
      -- produto composto (ex.: copão): sai dos componentes
      update produtos pr set estoque = pr.estoque - v_qtd * pc.quantidade
        from produto_composicao pc
       where pc.produto_id = v_prod and pr.id = pc.componente_id and pr.estoque is not null;
    else
      update produtos set estoque = coalesce(estoque, 0) - v_qtd where id = v_prod;
    end if;

    v_valor := v_valor + v_qtd * coalesce((select preco from produtos where id = v_prod), 0);
    v_lista := v_lista || jsonb_build_object('produto_id', v_prod, 'variacao_id', v_var, 'qtd', v_qtd,
                 'nome', coalesce(v_item ->> 'nome', (select nome from produtos where id = v_prod)));
    v_n := v_n + 1;
  end loop;

  perform set_config('app.estoque_motivo', '', true);
  perform set_config('app.estoque_origem', '', true);
  perform set_config('app.estoque_obs', '', true);

  if v_n = 0 then raise exception 'Nenhum produto para dar saída'; end if;

  perform _pdv_evento(c.id, v_op, 'saida_estoque', round(v_valor, 2), null, null,
    jsonb_build_object('motivo', v_motivo, 'rotulo', v_rot, 'observacao', v_obs, 'itens', v_lista), g.id);

  return jsonb_build_object('ok', true, 'itens', v_n, 'valor', round(v_valor, 2));
end $$;

revoke all on function public.pdv_saida_estoque(jsonb) from public, anon;
grant execute on function public.pdv_saida_estoque(jsonb) to authenticated;
