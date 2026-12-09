import { createClient } from "npm:@supabase/supabase-js@2.49.4";

// Recebe leads dos sites dos clientes (formulários) e grava no CRM do cliente.
// Sem JWT: o cliente é identificado pelo token (clientes.crm_token), enviado no campo "token" ou no header "x-crm-token".
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-crm-token",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
const txt = (v: unknown, max = 2000) => String(v ?? "").replace(/\0/g, "").trim().slice(0, max);
const CAMPOS = ["nome", "empresa", "email", "telefone", "interesse", "linha", "mensagem", "origem", "pagina", "token", "site"];

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ ok: false }, 405);
  let b: Record<string, unknown> = {};
  const tipo = req.headers.get("content-type") || "";
  try {
    if (tipo.includes("application/json")) b = await req.json();
    else { const f = await req.formData(); f.forEach((v, k) => { b[k] = typeof v === "string" ? v : ""; }); }
  } catch { return json({ ok: false, erro: "Formato inválido" }, 400); }
  if (txt(b.site)) return json({ ok: true }); // armadilha para robôs

  const token = txt(req.headers.get("x-crm-token") || b.token, 80);
  if (!token) return json({ ok: false, erro: "Token ausente" }, 401);
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const { data: cli } = await db.from("clientes").select("id").eq("crm_token", token).eq("crm_ativo", true).maybeSingle();
  if (!cli) return json({ ok: false, erro: "Token inválido" }, 401);

  const nome = txt(b.nome, 160);
  const email = txt(b.email, 160);
  const telefone = txt(b.telefone, 40);
  if (!nome || (!email && !telefone)) return json({ ok: false, erro: "Informe nome e e-mail ou telefone" }, 400);

  // limite simples contra abuso: no máximo 20 leads por minuto por cliente
  const desde = new Date(Date.now() - 60_000).toISOString();
  const { count } = await db.from("crm_leads").select("id", { count: "exact", head: true }).eq("cliente_id", cli.id).gte("criado_em", desde);
  if ((count || 0) >= 20) return json({ ok: false, erro: "Muitos envios, tente em instantes" }, 429);

  const extras: Record<string, string> = {};
  for (const [k, v] of Object.entries(b)) if (!CAMPOS.includes(k)) extras[k] = txt(v, 500);
  const { error } = await db.from("crm_leads").insert({
    cliente_id: cli.id, nome, email: email || null, telefone: telefone || null,
    empresa: txt(b.empresa, 160) || null, interesse: txt(b.interesse || b.linha, 120) || null,
    mensagem: txt(b.mensagem) || null, origem: txt(b.origem, 120) || "Site", pagina: txt(b.pagina, 300) || null, dados: extras,
  });
  if (error) return json({ ok: false, erro: "Não foi possível registrar" }, 500);
  return json({ ok: true });
});
