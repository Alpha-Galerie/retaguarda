// =====================================================================
// pdv-pix — cobrança Pix do PDV pelo Mercado Pago.
//
// O QR "estático" montado com a chave cadastrada falhava ("chave não
// encontrada"): a conta do Mercado Pago não tem a chave que estava no
// sistema. Aqui a cobrança é criada pela API do próprio Mercado Pago
// (mesma conta e mesmo MP_ACCESS_TOKEN do checkout do site): o QR sempre
// cai na conta certa, já vem com o valor, e o PDV consulta se foi pago —
// não depende de o operador conferir o app do banco.
//
//   POST { acao: "criar",  valor, referencia }  → { id, qr, status }
//   POST { acao: "status", id }                 → { id, status, valor }
//
// Só quem opera o PDV chama (is_pdv). A referência é o número da venda
// (PDV…): o webhook do site ignora, porque procura pedido pelo id.
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) =>
  new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ erro: "Método não permitido" }, 405);

  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
  });
  const { data: ok, error: eAuth } = await sb.rpc("is_pdv");
  if (eAuth || !ok) return json({ erro: "Sem acesso ao PDV" }, 403);

  const token = Deno.env.get("MP_ACCESS_TOKEN");
  if (!token) return json({ erro: "Mercado Pago não configurado (MP_ACCESS_TOKEN)." }, 503);

  let b: { acao?: string; valor?: number; referencia?: string; id?: string | number };
  try { b = await req.json(); } catch { return json({ erro: "Corpo inválido" }, 400); }

  try {
    if (b.acao === "criar") {
      const valor = Math.round(Number(b.valor) * 100) / 100;
      const ref = String(b.referencia ?? "").replace(/[^A-Za-z0-9_-]/g, "").slice(0, 60);
      if (!(valor > 0) || !ref) return json({ erro: "Valor ou referência inválidos" }, 400);
      const r = await fetch("https://api.mercadopago.com/v1/payments", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
          // Mesmo número + mesmo valor = mesma cobrança (reabrir a tela não cria outra).
          "X-Idempotency-Key": `pdv-${ref}-${valor.toFixed(2)}`,
        },
        body: JSON.stringify({
          transaction_amount: valor,
          payment_method_id: "pix",
          description: "Alpha Galerie · loja",
          external_reference: ref,
          date_of_expiration: new Date(Date.now() + 30 * 60 * 1000).toISOString(),
          payer: { email: "pagamento@alphagalerie.com.br" },
        }),
      });
      const p = await r.json();
      if (!r.ok) {
        console.error("MP criar pix", r.status, JSON.stringify(p));
        return json({ erro: "O Mercado Pago recusou a cobrança Pix: " + (p?.message ?? r.status) }, 502);
      }
      const td = p?.point_of_interaction?.transaction_data ?? {};
      if (!td.qr_code) return json({ erro: "O Mercado Pago não devolveu o QR do Pix." }, 502);
      return json({ id: String(p.id), status: p.status, qr: td.qr_code });
    }

    if (b.acao === "status") {
      const id = String(b.id ?? "").replace(/\D/g, "");
      if (!id) return json({ erro: "id inválido" }, 400);
      const r = await fetch(`https://api.mercadopago.com/v1/payments/${id}`, {
        headers: { Authorization: `Bearer ${token}` },
      });
      const p = await r.json();
      if (!r.ok) return json({ erro: "Não consegui consultar o pagamento", detalhe: p?.message }, 502);
      return json({ id: String(p.id), status: p.status, valor: p.transaction_amount });
    }

    return json({ erro: "Ação inválida" }, 400);
  } catch (e) {
    console.error(e);
    return json({ erro: "Falha ao falar com o Mercado Pago: " + (e instanceof Error ? e.message : String(e)) }, 502);
  }
});
