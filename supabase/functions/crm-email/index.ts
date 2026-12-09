import { createClient } from "npm:@supabase/supabase-js@2.49.4";

// Fila de e-mails automáticos do CRM dos clientes.
// Quem envia é SEMPRE o servidor do cliente (script crm-email.php no cPanel dele, com o remetente dele):
// esta função só entrega a fila e recebe o resultado. Sem JWT: o cliente é identificado pelo header x-crm-token.
//   POST {acao:"pendentes", limite?}           → e-mails a enviar agora (já marcados como "enviando")
//   POST {acao:"resultado", itens:[{id,ok,erro?}]}
//   POST {acao:"sair", chave}                  → descadastro pedido pelo lead (link no rodapé do e-mail)
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });
const txt = (v: unknown, max = 500) => String(v ?? "").replace(/\0/g, "").trim().slice(0, max);
const esc = (s: string) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

function preencher(modelo: string, v: Record<string, string>) {
  return modelo.replace(/\{\{\s*([a-z_]+)\s*\}\}/gi, (_, k) => v[k.toLowerCase()] ?? "");
}
function emHtml(texto: string) {
  // texto simples → parágrafos; links viram clicáveis
  return texto.split(/\n{2,}/).map((p) => "<p>" + esc(p).replace(/\n/g, "<br>")
    .replace(/(https?:\/\/[^\s<]+)/g, '<a href="$1">$1</a>') + "</p>").join("\n");
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ ok: false }, 405);
  let b: Record<string, unknown> = {};
  try { b = await req.json(); } catch { return json({ ok: false, erro: "Formato inválido" }, 400); }
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const token = txt(req.headers.get("x-crm-token") || b.token, 80);
  if (!token) return json({ ok: false, erro: "Token ausente" }, 401);
  const { data: cli } = await db.from("clientes").select("id,nome_empresa").eq("crm_token", token).eq("crm_ativo", true).maybeSingle();
  if (!cli) return json({ ok: false, erro: "Token inválido" }, 401);

  if (b.acao === "sair") {
    const chave = txt(b.chave, 64);
    if (!/^[0-9a-f]{32}$/.test(chave)) return json({ ok: false }, 400);
    const { data: env } = await db.from("crm_envios").select("id").eq("chave", chave).eq("cliente_id", cli.id).maybeSingle();
    if (!env) return json({ ok: false }, 404);
    await db.rpc("crm_emails_sair", { chave_envio: chave });
    return json({ ok: true });
  }

  if (b.acao === "resultado") {
    const itens = Array.isArray(b.itens) ? b.itens.slice(0, 100) : [];
    for (const i of itens as Record<string, unknown>[]) {
      const id = txt(i.id, 40);
      if (!/^[0-9a-f-]{36}$/.test(id)) continue;
      await db.rpc("crm_emails_resultado", { c: cli.id, envio: id, ok: i.ok === true, msg: txt(i.erro) || null });
    }
    return json({ ok: true });
  }

  if (b.acao === "pendentes") {
    const limite = Math.min(Math.max(Number(b.limite) || 20, 1), 100);
    const { data, error } = await db.rpc("crm_emails_pegar", { c: cli.id, limite });
    if (error) return json({ ok: false, erro: "Falha ao ler a fila" }, 500);
    const emails = (data || []).map((e: Record<string, string>) => {
      const v: Record<string, string> = {
        nome: e.lead_nome || "", primeiro_nome: (e.lead_nome || "").split(/\s+/)[0] || "", empresa: e.empresa || "",
        interesse: e.interesse || "", responsavel: e.responsavel || "", responsavel_email: e.responsavel_email || "",
        empresa_remetente: cli.nome_empresa || "",
      };
      const corpo = preencher(e.corpo || "", v);
      return { id: e.id, chave: e.chave, para: e.para, para_nome: e.lead_nome, assunto: preencher(e.assunto || "", v).replace(/[\r\n]+/g, " "),
        texto: corpo, html: emHtml(corpo), responder_para: e.responsavel_email || null };
    });
    return json({ ok: true, emails });
  }
  return json({ ok: false, erro: "Ação desconhecida" }, 400);
});
