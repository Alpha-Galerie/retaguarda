// =====================================================================
// pdv-identificar — reconhece por foto os produtos em cima do balcão.
//
// O PDV (iPad ou computador) manda a foto; esta função manda a foto e o
// catálogo ativo para o Claude, que devolve quais produtos do catálogo
// aparecem e em que quantidade. O operador confere numa tela de revisão
// antes de qualquer item entrar na conta — a IA sugere, quem decide é o
// operador.
//
// A chave da Anthropic fica só aqui, no servidor (secret
// ANTHROPIC_API_KEY do Supabase). Só usuário com acesso ao PDV chama.
// =====================================================================
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import Anthropic from "npm:@anthropic-ai/sdk@1.11.0";
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });
}

const SCHEMA = {
  type: "object",
  properties: {
    itens: {
      type: "array",
      items: {
        type: "object",
        properties: {
          produto_id: { type: "integer" },
          variacao_id: { anyOf: [{ type: "integer" }, { type: "null" }] },
          quantidade: { type: "integer" },
          confianca: { type: "string", enum: ["alta", "media", "baixa"] },
          motivo: { type: "string" },
        },
        required: ["produto_id", "variacao_id", "quantidade", "confianca", "motivo"],
        additionalProperties: false,
      },
    },
    nao_identificados: {
      type: "array",
      items: {
        type: "object",
        properties: { descricao: { type: "string" }, quantidade: { type: "integer" } },
        required: ["descricao", "quantidade"],
        additionalProperties: false,
      },
    },
  },
  required: ["itens", "nao_identificados"],
  additionalProperties: false,
};

const INSTRUCOES = `Você identifica produtos de uma tabacaria/headshop (sedas, piteiras, tabaco, essências de narguilé, bebidas, laricas, acessórios) numa foto tirada do balcão no momento da venda.

Tarefa: dizer quais produtos do CATÁLOGO abaixo aparecem na foto e quantas unidades de cada.

Como decidir:
- Use só ids do catálogo. Identifique pela marca, pelo texto da embalagem, pela cor e pelo formato. O catálogo vem no formato: id | código | nome | marca | subcategoria | variações (id:nome).
- Conte unidades físicas com cuidado: 3 latas iguais são quantidade 3. Uma caixa fechada conta como 1 unidade do produto "caixa" se ele existir no catálogo; senão, como as unidades que ela representa no nome do produto.
- Se o produto tem variações (sabores, cores), escolha a variação pelo texto visível na embalagem. Se não dá para ler o sabor, use a variação mais provável e marque confiança "baixa".
- Confiança "alta": marca e produto legíveis. "media": embalagem reconhecível, mas texto parcialmente legível ou dois produtos parecidos no catálogo. "baixa": palpite.
- O que aparece na foto mas não corresponde a nada do catálogo vai em nao_identificados, com uma descrição curta em português.
- Ignore o que claramente não está à venda: celular, carteira, maquininha, mãos, balcão, sacolas vazias.
- Em "motivo", escreva em poucas palavras o que você viu que justifica a escolha (ex.: "lata azul e prata escrito Red Bull").`;

// deno-lint-ignore no-explicit-any
async function montarCatalogo(sb: any): Promise<string> {
  const { data, error } = await sb
    .from("produtos")
    .select("id,codigo,nome,marca,subcategoria,variacoes(id,nome,ativo)")
    .eq("ativo", true)
    .order("id", { ascending: true })
    .limit(3000);
  if (error) throw new Error("catálogo: " + error.message);
  // Ordem e formato fixos: o catálogo vai em cache entre uma foto e outra.
  return (data ?? [])
    .map((p: any) => {
      const vars = (p.variacoes ?? [])
        .filter((v: any) => v.ativo)
        .sort((a: any, b: any) => a.id - b.id)
        .map((v: any) => `${v.id}:${v.nome}`)
        .join("; ");
      return [p.id, p.codigo ?? "", p.nome, p.marca ?? "", p.subcategoria ?? "", vars].join(" | ");
    })
    .join("\n");
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ erro: "Método não permitido" }, 405);

  // Só quem opera o PDV.
  const auth = req.headers.get("Authorization") ?? "";
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: auth } },
  });
  const { data: ok, error: errAuth } = await sb.rpc("is_pdv");
  if (errAuth || !ok) return json({ erro: "Sem acesso ao PDV" }, 403);

  const apiKey = Deno.env.get("ANTHROPIC_API_KEY");
  if (!apiKey) {
    return json({ erro: "O reconhecimento por foto ainda não foi ativado: falta cadastrar a chave ANTHROPIC_API_KEY nos Secrets das Edge Functions do Supabase." }, 503);
  }

  let corpo: { imagem?: string; tipo?: string };
  try {
    corpo = await req.json();
  } catch {
    return json({ erro: "Envie a foto em JSON" }, 400);
  }
  const imagem = (corpo.imagem ?? "").replace(/^data:[^;]+;base64,/, "");
  const tipo = corpo.tipo === "image/png" || corpo.tipo === "image/webp" ? corpo.tipo : "image/jpeg";
  if (!imagem || imagem.length > 7_000_000) return json({ erro: "Foto vazia ou grande demais" }, 400);

  try {
    const catalogo = await montarCatalogo(sb);
    const client = new Anthropic({ apiKey });
    const resposta = await client.beta.messages.create({
      model: "claude-opus-5-5",
      max_tokens: 16000,
      betas: ["server-side-fallback-2026-07-01"],
      fallbacks: "default",
      output_config: { effort: "medium", format: { type: "json_schema", schema: SCHEMA } },
      system: [
        { type: "text", text: INSTRUCOES },
        { type: "text", text: "CATÁLOGO:\n" + catalogo, cache_control: { type: "ephemeral" } },
      ],
      messages: [
        {
          role: "user",
          content: [
            { type: "image", source: { type: "base64", media_type: tipo, data: imagem } },
            { type: "text", text: "Quais produtos do catálogo estão nesta foto e quantas unidades de cada?" },
          ],
        },
      ],
    });

    if (resposta.stop_reason === "refusal") {
      return json({ erro: "A IA não conseguiu analisar esta foto. Tente outra foto ou lance manualmente." }, 422);
    }
    if (resposta.stop_reason === "max_tokens") {
      return json({ erro: "Foto com itens demais. Tire fotos de partes do balcão." }, 422);
    }
    const texto = resposta.content.find((b) => b.type === "text");
    if (!texto || texto.type !== "text") return json({ erro: "Resposta vazia da IA" }, 502);

    const resultado = JSON.parse(texto.text);
    return json({
      ...resultado,
      uso: {
        entrada: resposta.usage.input_tokens,
        cache: resposta.usage.cache_read_input_tokens ?? 0,
        saida: resposta.usage.output_tokens,
      },
    });
  } catch (e) {
    if (e instanceof Anthropic.AuthenticationError) {
      return json({ erro: "A chave ANTHROPIC_API_KEY cadastrada no Supabase é inválida." }, 503);
    }
    if (e instanceof Anthropic.RateLimitError) {
      return json({ erro: "Muitas fotos seguidas. Espere alguns segundos e tente de novo." }, 429);
    }
    if (e instanceof Anthropic.APIError) {
      console.error("anthropic", e.status, e.message);
      return json({ erro: "Serviço de IA indisponível agora (" + e.status + "). Lance manualmente." }, 502);
    }
    console.error(e);
    return json({ erro: "Falha ao analisar a foto: " + (e instanceof Error ? e.message : String(e)) }, 500);
  }
});
