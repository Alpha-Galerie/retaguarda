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

async function token(): Promise<string> {
  const clientId = Deno.env.get('IFOOD_CLIENT_ID')
  const clientSecret = Deno.env.get('IFOOD_CLIENT_SECRET')
  if (!clientId || !clientSecret) throw new Error('Segredos IFOOD_CLIENT_ID / IFOOD_CLIENT_SECRET não configurados')
  const r = await fetch(API + '/authentication/v1.0/oauth/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grantType: 'client_credentials', clientId, clientSecret }),
  })
  const txt = await r.text()
  if (!r.ok) throw new Error(`Autenticação no iFood falhou (${r.status}): ${txt.slice(0, 300)}`)
  const j = JSON.parse(txt)
  if (!j.accessToken) throw new Error('iFood não devolveu accessToken')
  return j.accessToken as string
}

async function get(tk: string, path: string) {
  const r = await fetch(API + path, { headers: { Authorization: 'Bearer ' + tk } })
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
    else return json({ erro: 'ação desconhecida' }, 400)
    await registrar(acao, true, res)
    return json({ ok: true, ...res as object })
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e)
    await registrar(acao || '?', false, { erro: msg })
    return json({ ok: false, erro: msg }, 500)
  }
})
