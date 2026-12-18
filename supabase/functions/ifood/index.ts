// =====================================================================
// ifood — ponte entre o sistema da Alpha Galerie e a API de parceiros do
// iFood (Merchant API).
//
// Segredos (Edge Functions → Secrets): IFOOD_CLIENT_ID, IFOOD_CLIENT_SECRET.
// Quem chama: o próprio banco, pela função public.ifood_chamar(acao, dados),
// que manda o cabeçalho x-ifood-gatilho (valor em public.ifood_privado,
// tabela que não é lida pela API). Sem o gatilho certo, nada acontece.
//
// Ações:
//   merchants : lista as lojas que o aplicativo enxerga, com detalhes e
//               catálogos, e grava em public.ifood_merchants.
//   catalogo  : envia para a loja ativa (ifood_merchants.ativo) todos os
//               produtos com no_ifood = true: categoria, nome, preço do
//               iFood, código PDV (= id do produto) e estoque. Roda em
//               segundo plano; o resultado de cada item fica em
//               public.ifood_itens e o resumo em public.ifood_eventos.
//               dados.limite = N envia só os N primeiros (teste).
//   polling   : (pg_cron, 30 s) lê os eventos de pedidos, grava em
//               public.ifood_pedidos e confirma o recebimento (acknowledgment).
//   pedido    : dados { order_id, acao: confirm|readyToPickup|dispatch|
//               requestCancellation, motivo?, motivo_texto? } — ação do PDV.
// Toda chamada fica registrada em public.ifood_eventos (sem segredos).
// =====================================================================

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

const API = 'https://merchant-api.ifood.com.br'

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })

const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false },
})

async function registrar(acao: string, ok: boolean, detalhe: unknown) {
  await db.from('ifood_eventos').insert({ acao, ok, detalhe })
}

// Token do iFood reaproveitado até perto de expirar (o iFood pede para não
// gerar um novo a cada chamada). Fica em memória e em ifood_privado.
// Vale só para o mesmo IFOOD_CLIENT_ID: trocar de aplicativo gera token novo.
let tokenMem: { t: string; exp: number; c: string } | null = null

async function token(): Promise<string> {
  const agora = Date.now()
  const clientId = Deno.env.get('IFOOD_CLIENT_ID')
  const clientSecret = Deno.env.get('IFOOD_CLIENT_SECRET')
  if (!clientId || !clientSecret) throw new Error('Segredos IFOOD_CLIENT_ID / IFOOD_CLIENT_SECRET não configurados')
  const valido = (j: typeof tokenMem) => !!j?.t && j.c === clientId && j.exp - agora > 5 * 60_000
  if (valido(tokenMem)) return tokenMem!.t
  const { data: salvo } = await db.from('ifood_privado').select('valor').eq('chave', 'token').maybeSingle()
  if (salvo?.valor) {
    try {
      const j = JSON.parse(salvo.valor)
      if (valido(j)) { tokenMem = j; return j.t }
    } catch { /* gera outro */ }
  }
  const r = await fetch(API + '/authentication/v1.0/oauth/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grantType: 'client_credentials', clientId, clientSecret }),
  })
  const txt = await r.text()
  if (!r.ok) throw new Error(`Autenticação no iFood falhou (${r.status}): ${txt.slice(0, 300)}`)
  const j = JSON.parse(txt)
  if (!j.accessToken) throw new Error('iFood não devolveu accessToken')
  tokenMem = { t: j.accessToken, exp: agora + (Number(j.expiresIn) || 3600) * 1000, c: clientId }
  await db.from('ifood_privado').upsert({ chave: 'token', valor: JSON.stringify(tokenMem) })
  return tokenMem.t
}

async function get(tk: string, path: string) { return chamar(tk, 'GET', path) }

async function chamar(tk: string, method: string, path: string, corpo?: unknown, repetiu = false) {
  const r = await fetch(API + path, {
    method,
    headers: { Authorization: 'Bearer ' + tk, ...(corpo !== undefined ? { 'Content-Type': 'application/json' } : {}) },
    body: corpo !== undefined ? JSON.stringify(corpo) : undefined,
  })
  if (r.status === 401 && !repetiu) {
    tokenMem = null
    await db.from('ifood_privado').delete().eq('chave', 'token')
    return chamar(await token(), method, path, corpo, true)
  }
  const txt = await r.text()
  let body: unknown = txt
  try { body = txt ? JSON.parse(txt) : null } catch { /* texto */ }
  return { status: r.status, ok: r.ok, body }
}

async function merchants() {
  const tk = await token()
  const lista = await get(tk, '/merchant/v1.0/merchants')
  if (!lista.ok) throw new Error(`Lista de lojas falhou (${lista.status}): ${JSON.stringify(lista.body).slice(0, 300)}`)
  const lojas = (lista.body as Array<{ id: string; name?: string }>) || []
  const out = []
  for (const m of lojas) {
    const [det, cat] = await Promise.all([
      get(tk, `/merchant/v1.0/merchants/${m.id}`),
      get(tk, `/catalog/v2.0/merchants/${m.id}/catalogs`),
    ])
    const dados = { resumo: m, detalhes: det.body, catalogos: cat.body, status_catalogos: cat.status }
    await db.from('ifood_merchants').upsert({ id: m.id, nome: m.name ?? null, dados, atualizado_em: new Date().toISOString() })
    out.push({ id: m.id, nome: m.name })
  }
  return { lojas: out.length, lista: out }
}

const curto = (b: unknown) => (typeof b === 'string' ? b : JSON.stringify(b)).slice(0, 400)

async function catalogo(limite?: number) {
  const { data: loja } = await db.from('ifood_merchants').select('id, nome').eq('ativo', true).maybeSingle()
  if (!loja) throw new Error('Nenhuma loja iFood marcada como ativa')
  const mid = loja.id as string
  const tk = await token()

  const cats = await get(tk, `/catalog/v2.0/merchants/${mid}/catalogs`)
  if (!cats.ok) throw new Error(`Catálogos (${cats.status}): ${curto(cats.body)}`)
  const catalogId = (cats.body as Array<{ catalogId: string }>)[0]?.catalogId
  if (!catalogId) throw new Error('Loja sem catálogo')

  // Categorias que já existem no iFood
  const { data: catMap } = await db.from('ifood_categorias').select('nome, categoria_id').eq('merchant_id', mid)
  const categorias = new Map((catMap || []).map((c) => [c.nome as string, c.categoria_id as string]))
  const existentes = await get(tk, `/catalog/v2.0/merchants/${mid}/catalogs/${catalogId}/categories`)
  if (existentes.ok && Array.isArray(existentes.body)) {
    for (const c of existentes.body as Array<{ id: string; name: string }>) {
      if (!categorias.has(c.name)) {
        categorias.set(c.name, c.id)
        await db.from('ifood_categorias').upsert({ merchant_id: mid, nome: c.name, categoria_id: c.id })
      }
    }
  }

  let q = db.from('produtos')
    .select('id, nome, descricao, preco, preco_ifood, estoque, subcategoria')
    .eq('no_ifood', true).eq('ativo', true).order('subcategoria').order('nome')
  if (limite) q = q.limit(limite)
  const { data: prods, error } = await q
  if (error) throw new Error('Produtos: ' + error.message)

  const { data: mapa } = await db.from('ifood_itens').select('produto_id, item_id, product_uuid').eq('merchant_id', mid)
  const ids = new Map((mapa || []).map((m) => [Number(m.produto_id), m]))

  let ok = 0, falhas = 0, seq = categorias.size
  const erros: unknown[] = []
  for (const [i, p] of (prods || []).entries()) {
    const nomeCat = await db.rpc('ifood_categoria_de', { p_sub: p.subcategoria }).then((r) => r.data as string)
    let categoryId = categorias.get(nomeCat)
    if (!categoryId) {
      const c = await chamar(tk, 'POST', `/catalog/v2.0/merchants/${mid}/catalogs/${catalogId}/categories`,
        { name: nomeCat, status: 'AVAILABLE', template: 'DEFAULT', sequence: seq++ })
      categoryId = (c.body as { id?: string })?.id
      if (!c.ok || !categoryId) { falhas++; erros.push({ categoria: nomeCat, status: c.status, resp: curto(c.body) }); continue }
      categorias.set(nomeCat, categoryId)
      await db.from('ifood_categorias').upsert({ merchant_id: mid, nome: nomeCat, categoria_id: categoryId })
    }

    let m = ids.get(p.id)
    if (!m) {
      const { data: novo } = await db.from('ifood_itens').upsert({ merchant_id: mid, produto_id: p.id, categoria: nomeCat })
        .select('produto_id, item_id, product_uuid').single()
      m = novo!
    }
    const preco = Number(p.preco_ifood) > 0 ? Number(p.preco_ifood) : Number(p.preco)
    const estoque = Math.max(0, Number(p.estoque) || 0)
    const status = estoque > 0 ? 'AVAILABLE' : 'UNAVAILABLE'
    const corpo = {
      item: {
        id: m.item_id, type: 'DEFAULT', categoryId, status, productId: m.product_uuid,
        externalCode: String(p.id), index: i, price: { value: preco, originalValue: preco },
      },
      products: [{ id: m.product_uuid, externalCode: String(p.id), name: String(p.nome).slice(0, 100),
                   description: (p.descricao || '').slice(0, 1000) }],
      optionGroups: [], options: [],
    }
    const r = await chamar(tk, 'PUT', `/catalog/v2.0/merchants/${mid}/items`, corpo)
    let erro: string | null = r.ok ? null : `${r.status}: ${curto(r.body)}`
    if (r.ok) {
      const inv = await chamar(tk, 'POST', `/catalog/v2.0/merchants/${mid}/inventory`, { productId: m.product_uuid, amount: estoque })
      if (!inv.ok) erro = `estoque ${inv.status}: ${curto(inv.body)}`
    }
    await db.from('ifood_itens').update({
      categoria: nomeCat, enviado_em: new Date().toISOString(), erro,
      preco_enviado: r.ok ? preco : null, estoque_enviado: r.ok ? estoque : null,
    }).eq('merchant_id', mid).eq('produto_id', p.id)
    if (r.ok) ok++; else { falhas++; if (erros.length < 5) erros.push({ produto: p.id, erro }) }
  }
  return { loja: loja.nome, catalogId, enviados: ok, falhas, total: (prods || []).length, erros }
}

// ── Pedidos ─────────────────────────────────────────────────────────────
const STATUS: Record<string, string> = {
  PLC: 'PLACED', CFM: 'CONFIRMED', SPS: 'PREPARATION_STARTED', RTP: 'READY_TO_PICKUP',
  DSP: 'DISPATCHED', CON: 'CONCLUDED', CAN: 'CANCELLED',
}
const ORDEM = ['PLACED', 'CONFIRMED', 'PREPARATION_STARTED', 'READY_TO_PICKUP', 'DISPATCHED', 'CONCLUDED', 'CANCELLED']
const avanca = (de: string | null | undefined, para: string) =>
  !de || para === 'CANCELLED' || (de !== 'CANCELLED' && de !== 'CONCLUDED' && ORDEM.indexOf(para) > ORDEM.indexOf(de))

type Evento = { id: string; code?: string; fullCode?: string; orderId: string; merchantId?: string }

async function gravarPedido(tk: string, orderId: string) {
  const d = await get(tk, `/order/v1.0/orders/${orderId}`)
  if (!d.ok) throw new Error(`Pedido ${orderId} (${d.status}): ${curto(d.body)}`)
  // deno-lint-ignore no-explicit-any
  const o = d.body as any
  const motivos = await get(tk, `/order/v1.0/orders/${orderId}/cancellationReasons`)
  await db.from('ifood_pedidos').upsert({
    order_id: orderId,
    merchant_id: o?.merchant?.id ?? null,
    display_id: o?.displayId ?? null,
    tipo: o?.orderType ?? null,
    entrega_por: o?.delivery?.deliveredBy ?? null,
    cliente: o?.customer?.name ?? null,
    total: o?.total?.orderAmount ?? null,
    dados: o,
    motivos_cancel: motivos.ok ? motivos.body : null,
    atualizado_em: new Date().toISOString(),
  }, { onConflict: 'order_id' })
}

async function polling() {
  const tk = await token()
  const r = await get(tk, '/order/v1.0/events:polling')
  if (r.status === 204 || !r.body || (Array.isArray(r.body) && r.body.length === 0)) return { eventos: 0 }
  if (!r.ok) throw new Error(`Polling (${r.status}): ${curto(r.body)}`)
  const eventos = r.body as Evento[]
  const lidos: { id: string }[] = []
  const resumo: unknown[] = []
  for (const e of eventos) {
    const code = e.code || ''
    try {
      const { data: atual } = await db.from('ifood_pedidos').select('status').eq('order_id', e.orderId).maybeSingle()
      if (!atual) await gravarPedido(tk, e.orderId)
      const novo = STATUS[code]
      if (novo && avanca(atual?.status ?? (novo === 'PLACED' ? null : 'PLACED'), novo)) {
        await db.from('ifood_pedidos').update({ status: novo, atualizado_em: new Date().toISOString() }).eq('order_id', e.orderId)
      } else if (code === 'CAR') {
        await db.from('ifood_pedidos').update({ erro: 'O iFood recusou o pedido de cancelamento', acao_em_curso: null })
          .eq('order_id', e.orderId)
      }
      lidos.push({ id: e.id })
      resumo.push({ pedido: e.orderId, evento: e.fullCode || code })
    } catch (err) {
      // Sem acknowledgment: o iFood manda o evento de novo no próximo ciclo.
      resumo.push({ pedido: e.orderId, evento: code, erro: err instanceof Error ? err.message : String(err) })
    }
  }
  if (lidos.length) {
    const ack = await chamar(tk, 'POST', '/order/v1.0/events/acknowledgment', lidos)
    if (!ack.ok) resumo.push({ acknowledgment: ack.status, resp: curto(ack.body) })
  }
  return { eventos: eventos.length, confirmados: lidos.length, resumo }
}

const OTIMISTA: Record<string, string> = { confirm: 'CONFIRMED', readyToPickup: 'READY_TO_PICKUP', dispatch: 'DISPATCHED' }

// deno-lint-ignore no-explicit-any
async function acaoPedido(d: any) {
  const id = String(d?.order_id || '')
  const acao = String(d?.acao || '')
  if (!id || !['confirm', 'readyToPickup', 'dispatch', 'requestCancellation'].includes(acao)) throw new Error('Ação inválida')
  const tk = await token()
  const corpo = acao === 'requestCancellation'
    ? { reason: String(d?.motivo_texto || 'Cancelado pela loja').slice(0, 250), cancellationCode: String(d?.motivo || '') }
    : undefined
  const r = await chamar(tk, 'POST', `/order/v1.0/orders/${id}/${acao}`, corpo)
  const agora = new Date().toISOString()
  if (!r.ok) {
    await db.from('ifood_pedidos').update({ acao_em_curso: null, erro: `iFood (${r.status}): ${curto(r.body)}`, atualizado_em: agora }).eq('order_id', id)
    throw new Error(`${acao} ${id} (${r.status}): ${curto(r.body)}`)
  }
  const upd: Record<string, unknown> = { acao_em_curso: acao === 'requestCancellation' ? 'requestCancellation' : null, erro: null, atualizado_em: agora }
  const { data: atual } = await db.from('ifood_pedidos').select('status').eq('order_id', id).maybeSingle()
  if (OTIMISTA[acao] && avanca(atual?.status, OTIMISTA[acao])) upd.status = OTIMISTA[acao]
  await db.from('ifood_pedidos').update(upd).eq('order_id', id)
  return { pedido: id, acao, status: r.status }
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ erro: 'use POST' }, 405)
  const { data: g } = await db.from('ifood_privado').select('valor').eq('chave', 'gatilho').maybeSingle()
  if (!g?.valor || req.headers.get('x-ifood-gatilho') !== g.valor) return json({ erro: 'não autorizado' }, 401)

  let acao = ''
  try {
    const body = await req.json().catch(() => ({}))
    acao = String(body.acao || '')
    let res: unknown
    if (acao === 'merchants') res = await merchants()
    else if (acao === 'polling') {
      // A cada 30 s: só registra quando houve evento, para não lotar o log.
      const p = await polling()
      if (p.eventos > 0) await registrar('polling', true, p)
      return json({ ok: true, ...p })
    }
    else if (acao === 'pedido') res = await acaoPedido(body?.dados)
    else if (acao === 'catalogo') {
      // Envio longo: responde já e termina em segundo plano.
      const limite = Number(body?.dados?.limite) || undefined
      const tarefa = catalogo(limite)
        .then((r) => registrar('catalogo', r.falhas === 0, r))
        .catch((e) => registrar('catalogo', false, { erro: e instanceof Error ? e.message : String(e) }))
      // @ts-ignore EdgeRuntime existe no Supabase
      EdgeRuntime.waitUntil(tarefa)
      return json({ ok: true, iniciado: true })
    }
    else return json({ erro: 'ação desconhecida' }, 400)
    await registrar(acao, true, res)
    return json({ ok: true, ...res as object })
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e)
    await registrar(acao || '?', false, { erro: msg })
    return json({ ok: false, erro: msg }, 500)
  }
})
