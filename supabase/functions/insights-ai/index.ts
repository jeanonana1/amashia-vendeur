// Amachia Business AI (formule BUSINESS) : assistant qui répond à partir des données réelles d'Amachia Insights.
// - L'IA n'a JAMAIS accès à la base ni à du SQL : elle dispose d'outils qui appellent les fonctions Insights
//   avec le jeton du vendeur connecté → mêmes règles de confidentialité, de seuils et de formule que les écrans.
// - Fournisseur / modèle : AI_PROVIDER (gemini) et AI_MODEL ; clé dans le secret GEMINI_API_KEY (jamais renvoyée).
// - Quota mensuel, limite par minute, cache des questions identiques sur la même mise à jour des données.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const URL_ = Deno.env.get("SUPABASE_URL")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const admin = createClient(URL_, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const API = "https://generativelanguage.googleapis.com/v1beta/models";

const SYSTEM = `Tu es Amachia Business AI, l'assistant d'intelligence commerciale des vendeurs de la marketplace Amachia (Cameroun).
Règles impératives :
- Réponds en français simple, court et concret, pour un commerçant sans connaissance en statistiques.
- N'invente JAMAIS un chiffre : cite uniquement les données renvoyées par les outils. Appelle les outils nécessaires avant de répondre.
- Indique toujours la période analysée et la date de mise à jour des données (champ updated_at de ctx).
- Si les données sont vides ou insuffisantes (règle des vendeurs minimum, seuils), dis-le clairement et explique pourquoi.
- Sépare les FAITS (données) des RECOMMANDATIONS (ton avis), avec des intitulés « Les chiffres » et « Mon conseil ».
- Ne révèle jamais d'information sur un vendeur précis ; si on te le demande, refuse poliment.
- Les chiffres des autres vendeurs sont des fourchettes ou des pourcentages : ne les présente jamais comme exacts.
- Montants en FCFA.`;

type Tool = { name: string; description: string; params: Record<string, { type: string; description: string; enum?: string[] }>; rpc: string; map: (a: Record<string, unknown>) => Record<string, unknown> };
const P = {
  days: { type: "INTEGER", description: "Période en jours (7, 30 ou 90). Par défaut 30." },
  category: { type: "STRING", description: "Identifiant de catégorie (ex. telephones, fashion, electronics, informatique, beauty) ; vide pour toutes." },
  city: { type: "STRING", description: "Ville : Douala, Yaoundé, autres ; vide pour toutes." },
};
const std = (a: Record<string, unknown>) => ({ _days: Number(a.days) || 30, _category: (a.category as string) || null, _city: (a.city as string) || null });
const TOOLS: Tool[] = [
  { name: "get_top_sales", description: "Meilleures ventes définitives (catégories et produits) sur la période.", params: P, rpc: "insights_top_sales", map: std },
  { name: "get_searches", description: "Termes les plus recherchés par les clients et ceux introuvables (peu ou pas de résultats).", params: P, rpc: "insights_searches", map: std },
  { name: "get_unmet_searches", description: "Recherches des clients sans résultat ou presque : produits demandés mais pas proposés.", params: P, rpc: "insights_searches", map: std },
  { name: "get_views", description: "Produits et catégories les plus consultés, évolution et taux de conversion.", params: P, rpc: "insights_views", map: std },
  { name: "get_trending", description: "Recherches et catégories en forte progression par rapport à la période précédente.", params: P, rpc: "insights_trends", map: std },
  { name: "get_competition", description: "Niveau de concurrence par catégorie et fourchettes de prix.", params: { category: P.category }, rpc: "insights_competition", map: (a) => ({ _category: (a.category as string) || null }) },
  { name: "get_opportunities", description: "Opportunités : forte demande et faible concurrence, avec un score et une explication.", params: P, rpc: "insights_opportunities", map: std },
  { name: "get_my_shop_stats", description: "Statistiques exactes de la boutique du vendeur connecté (ses ventes, visites, position de ses prix).", params: { days: P.days }, rpc: "insights_my_shop", map: (a) => ({ _days: Number(a.days) || 30 }) },
];
const decl = TOOLS.map((t) => ({ name: t.name, description: t.description, parameters: { type: "OBJECT", properties: t.params } }));

async function sha(s: string) {
  const b = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));
  return Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
}

async function gemini(key: string, contents: unknown[]) {
  const models = [Deno.env.get("AI_MODEL"), "gemini-flash-latest", "gemini-3.1-flash-lite", "gemini-flash-lite-latest", "gemini-2.5-flash-lite"].filter(Boolean) as string[];
  let last = "";
  for (const m of models) {
    const r = await fetch(`${API}/${m}:generateContent`, {
      method: "POST", headers: { "Content-Type": "application/json", "x-goog-api-key": key },
      body: JSON.stringify({ systemInstruction: { parts: [{ text: SYSTEM }] }, contents, tools: [{ functionDeclarations: decl }], generationConfig: { temperature: 0.2 } }),
      signal: AbortSignal.timeout(45_000),
    });
    if (r.ok) return { out: await r.json(), model: m };
    last = `${r.status}`;
    if (![429, 500, 503, 404].includes(r.status)) break;
  }
  throw new Error(`IA indisponible (${last})`);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if ((Deno.env.get("AI_PROVIDER") || "gemini") !== "gemini") return json({ error: "Fournisseur d'IA non pris en charge." }, 500);
  const key = Deno.env.get("GEMINI_API_KEY");
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "Non connecté" }, 401);
  const user = createClient(URL_, ANON, { global: { headers: { Authorization: `Bearer ${token}` } }, auth: { persistSession: false } });
  let body: { question?: string; conversation_id?: string } = {};
  try { body = await req.json(); } catch { /* vide */ }
  const question = String(body.question || "").trim().slice(0, 1000);
  const conv = /^[0-9a-f-]{36}$/i.test(body.conversation_id || "") ? body.conversation_id! : crypto.randomUUID();
  if (question.length < 3) return json({ error: "Posez une question." }, 400);

  const { data: begin, error: be } = await user.rpc("insights_ai_begin");
  if (be) return json({ error: be.message }, 403);
  if (!begin?.ok) return json({ blocked: begin?.reason, message: begin?.message }, 200);
  if (!key) return json({ unavailable: true, message: "Business AI est momentanément indisponible. Le reste d'Insights fonctionne normalement." });

  // même question, même vendeur, même mise à jour des données → réponse en cache (aucun coût)
  const cacheKey = await sha(`${begin.seller_id}|${question.toLowerCase().replace(/\s+/g, " ")}|${begin.updated_at}`);
  const { data: cached } = await admin.rpc("insights_ai_cache_get", { _key: cacheKey });
  if (cached?.answer) {
    await user.rpc("insights_ai_record", { _conversation: conv, _question: question, _answer: cached.answer, _data: cached.data ?? null, _tokens_in: 0, _tokens_out: 0, _cached: true });
    return json({ ...cached, conversation_id: conv, cached: true, used: begin.used + 1, quota: begin.quota });
  }

  // contexte : derniers échanges de cette conversation
  const { data: hist } = await user.from("insights_ai_messages").select("role, content").eq("conversation_id", conv).order("created_at", { ascending: false }).limit(6);
  const contents: Record<string, unknown>[] = (hist ?? []).reverse().map((m: { role: string; content: string }) => ({ role: m.role === "assistant" ? "model" : "user", parts: [{ text: m.content }] }));
  contents.push({ role: "user", parts: [{ text: question }] });

  const used: { tool: string; args: unknown; result: unknown }[] = [];
  let tin = 0, tout = 0, answer = "";
  try {
    for (let round = 0; round < 5; round++) {
      const { out } = await gemini(key, contents);
      tin += out?.usageMetadata?.promptTokenCount ?? 0;
      tout += (out?.usageMetadata?.candidatesTokenCount ?? 0) + (out?.usageMetadata?.thoughtsTokenCount ?? 0);
      const parts: Record<string, unknown>[] = out?.candidates?.[0]?.content?.parts ?? [];
      const calls = parts.filter((p) => p.functionCall);
      if (!calls.length) { answer = parts.map((p) => (p.text as string) ?? "").join("").trim(); break; }
      contents.push({ role: "model", parts });   // parties renvoyées telles quelles (signatures de raisonnement comprises)
      const responses = [];
      for (const c of calls) {
        const fc = c.functionCall as { name: string; args?: Record<string, unknown> };
        const t = TOOLS.find((x) => x.name === fc.name);
        let result: unknown = { error: "Outil inconnu" };
        if (t) {
          const { data, error } = await user.rpc(t.rpc, t.map(fc.args ?? {}));
          result = error ? { error: error.message } : data;
          if (data && typeof data === "object") delete (data as Record<string, unknown>).weights;
        }
        used.push({ tool: fc.name, args: fc.args ?? {}, result });
        responses.push({ functionResponse: { name: fc.name, response: { content: result } } });
      }
      contents.push({ role: "user", parts: responses });
    }
  } catch (e) {
    console.error("[insights-ai]", (e as Error).message);
    return json({ unavailable: true, message: "Business AI est momentanément indisponible. Réessayez dans quelques minutes ; le reste d'Insights fonctionne normalement." });
  }
  if (!answer) answer = "Je n'ai pas pu formuler de réponse à partir des données disponibles. Reformulez votre question.";

  // chiffres utilisés, affichés sous la réponse pour vérification
  const data = used.map((u) => ({ tool: u.tool, args: u.args, result: u.result }));
  await user.rpc("insights_ai_record", { _conversation: conv, _question: question, _answer: answer, _data: data, _tokens_in: tin, _tokens_out: tout, _cached: false });
  await admin.rpc("insights_ai_cache_put", { _key: cacheKey, _answer: { answer, data } });
  return json({ answer, data, conversation_id: conv, used: begin.used + 1, quota: begin.quota });
});
