// Empreintes d'images produits avec Google Gemini Embedding 2.
// - La clé est lue UNIQUEMENT dans le secret GEMINI_API_KEY (jamais dans le code, jamais renvoyée, jamais journalisée).
// - Modèle : secret GEMINI_EMBEDDING_MODEL (par défaut « gemini-embedding-2 ») ; dimension 768, vecteurs normalisés.
// - mode « sweep » (tâche planifiée chaque minute) : traite la file par petits lots ; erreur 429 → nouvelle tentative espacée.
// - mode « match » (site vendeur, utilisateur connecté) : empreinte d'une photo → produits de référence les plus proches.
// - Sans clé ou clé invalide : la reconnaissance se désactive proprement (état visible dans l'admin), rien d'autre n'est bloqué.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import { Image } from "https://deno.land/x/imagescript@1.3.0/mod.ts";

const DIMS = 768;
const BATCH = 5;            // palier gratuit : petits lots
const MAX_BYTES = 6_000_000;
const API = "https://generativelanguage.googleapis.com/v1beta/models";

const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const model = () => (Deno.env.get("GEMINI_EMBEDDING_MODEL") || "gemini-embedding-2").replace(/^models\//, "").trim();

class GeminiError extends Error { constructor(msg: string, public status: number) { super(msg); } }

function b64(bytes: Uint8Array): string {
  let s = ""; const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) s += String.fromCharCode(...bytes.subarray(i, i + chunk));
  return btoa(s);
}

/** Photo téléchargée puis réduite à 512 px de côté (JPEG/PNG) ; WebP et autres : envoyés tels quels (déjà compressés). */
async function loadImage(url: string): Promise<{ data: string; mime: string }> {
  const r = await fetch(url, { signal: AbortSignal.timeout(20_000) });
  if (!r.ok) throw new GeminiError(`Photo inaccessible (${r.status})`, 404);
  let bytes = new Uint8Array(await r.arrayBuffer());
  let mime = (r.headers.get("content-type") || "image/jpeg").split(";")[0].trim();
  if (!mime.startsWith("image/")) throw new GeminiError("Le fichier n'est pas une image", 415);
  if (mime === "image/jpeg" || mime === "image/png") {
    try {
      const img = await Image.decode(bytes);
      if (Math.max(img.width, img.height) > 512) {
        img.width >= img.height ? img.resize(512, Image.RESIZE_AUTO) : img.resize(Image.RESIZE_AUTO, 512);
      }
      bytes = await img.encodeJPEG(85);
      mime = "image/jpeg";
    } catch { /* image gardée telle quelle */ }
  }
  if (bytes.length > MAX_BYTES) throw new GeminiError("Photo trop lourde", 413);
  return { data: b64(bytes), mime };
}

function normalize(v: number[]): number[] {
  const n = Math.sqrt(v.reduce((s, x) => s + x * x, 0)) || 1;
  return v.map((x) => x / n);
}

type Part = { text: string } | { inline_data: { mime_type: string; data: string } };
/** Appel Gemini (une image) ; jamais de clé dans les messages d'erreur. */
async function embed(key: string, img: { data: string; mime: string }): Promise<number[]> {
  return embedParts(key, [{ inline_data: { mime_type: img.mime, data: img.data } }]);
}
/** Empreinte d'un contenu multimodal (texte + photos) : une seule empreinte pour l'ensemble. */
async function embedParts(key: string, parts: Part[]): Promise<number[]> {
  const m = model();
  const res = await fetch(`${API}/${m}:embedContent`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "x-goog-api-key": key },
    body: JSON.stringify({
      model: `models/${m}`,
      content: { parts },
      output_dimensionality: DIMS,
    }),
    signal: AbortSignal.timeout(30_000),
  });
  if (!res.ok) {
    let msg = `Gemini ${res.status}`;
    try { const e = await res.json(); msg = `Gemini ${res.status} : ${String(e?.error?.message ?? "").slice(0, 200)}`; } catch { /* ignore */ }
    throw new GeminiError(msg.replace(/key=[^&\s]+/gi, "key=***"), res.status);
  }
  const out = await res.json();
  const values: number[] | undefined = out?.embedding?.values ?? out?.embeddings?.[0]?.values;
  if (!values?.length) throw new GeminiError("Réponse Gemini sans empreinte", 502);
  if (values.length !== DIMS) throw new GeminiError(`Dimension inattendue (${values.length})`, 502);
  return normalize(values);
}

const keyProblem = (s: number) => s === 400 || s === 401 || s === 403;

async function sweep(key: string | undefined) {
  if (!key) {
    console.warn("[image-embed] GEMINI_API_KEY absente : reconnaissance d'image désactivée.");
    await admin.rpc("image_ai_set_state", { _enabled: false, _key_present: false, _model: model(), _error: "Clé GEMINI_API_KEY absente des secrets Supabase : reconnaissance d'image désactivée." });
    return { disabled: true };
  }
  const { data: jobs, error } = await admin.rpc("image_embed_claim", { _n: BATCH });
  if (error) throw error;
  let ok = 0, errors = 0, limited = 0, lastError: string | null = null, keyBad = false;
  for (const job of (jobs ?? []) as { id: string; image_url: string }[]) {
    if (limited || keyBad) { await admin.rpc("image_embed_fail", { _job: job.id, _error: lastError ?? "Reporté", _rate_limited: true }); continue; }
    try {
      const img = await loadImage(job.image_url);
      const vec = await embed(key, img);
      await admin.rpc("image_embed_save", { _job: job.id, _vec: `[${vec.join(",")}]`, _model: model(), _dims: DIMS });
      ok++;
    } catch (e) {
      const st = e instanceof GeminiError ? e.status : 0;
      lastError = (e as Error).message;
      if (st === 429 || st === 503) { limited++; await admin.rpc("image_embed_fail", { _job: job.id, _error: lastError, _rate_limited: true }); continue; }
      if (keyProblem(st) && /api key|permission|unauth|invalid.*key|API_KEY/i.test(lastError)) {
        keyBad = true; errors++;
        await admin.rpc("image_embed_fail", { _job: job.id, _error: "Clé Gemini refusée", _rate_limited: true });
        continue;
      }
      errors++;
      await admin.rpc("image_embed_fail", { _job: job.id, _error: lastError, _rate_limited: false, _permanent: st === 404 || st === 413 || st === 415 });
    }
  }
  if (ok + errors + limited > 0) await admin.rpc("image_ai_log", { _model: model(), _ok: ok, _errors: errors, _rate_limited: limited });
  if (keyBad) console.error("[image-embed] Clé Gemini refusée : reconnaissance d'image désactivée.");
  await admin.rpc("image_ai_set_state", {
    _enabled: !keyBad, _key_present: true, _model: model(),
    _error: keyBad ? "Clé GEMINI_API_KEY refusée par Google (invalide ou sans accès au modèle)." : limited ? "Limite de débit atteinte (palier gratuit) : nouvelles tentatives programmées." : lastError,
  });
  return { ok, errors, rate_limited: limited };
}

async function match(req: Request, key: string | undefined, body: { image_url?: string }) {
  // utilisateur connecté obligatoire
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(token);
  if (!u?.user) return json({ error: "Non connecté" }, 401);
  if (!key) return json({ disabled: true, matches: [] });
  const url = String(body.image_url || "");
  if (!/^https:\/\/[a-z0-9-]+\.supabase\.co\/storage\/v1\/object\/public\//i.test(url)) return json({ matches: [] });
  const { data: st } = await admin.from("reassign_settings").select("image_similarity").eq("id", 1).maybeSingle();
  try {
    const vec = await embed(key, await loadImage(url));
    await admin.rpc("image_ai_log", { _model: model(), _ok: 1, _errors: 0, _rate_limited: 0 });
    const { data: seller } = await admin.from("sellers").select("id").eq("owner_id", u.user.id).maybeSingle();
    const { data } = await admin.rpc("match_refs_by_vector", { _vec: `[${vec.join(",")}]`, _threshold: st?.image_similarity ?? 0.85, _exclude_seller: seller?.id ?? null });
    return json({ matches: data ?? [] });
  } catch (e) {
    const s = e instanceof GeminiError ? e.status : 0;
    await admin.rpc("image_ai_log", { _model: model(), _ok: 0, _errors: s === 429 ? 0 : 1, _rate_limited: s === 429 ? 1 : 0 });
    // jamais bloquant : le site vendeur garde les suggestions par le nom
    return json({ matches: [], unavailable: true });
  }
}


/* ---------------- Essai comparatif (temporaire, protégé par un jeton enregistré en base) ---------------- */
const cos = (a: number[], b: number[]) => Math.round(a.reduce((s, x, i) => s + x * b[i], 0) * 1000) / 1000;
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
async function identify(key: string, title: string, imgs: { data: string; mime: string }[]) {
  const models = [Deno.env.get("GEMINI_VISION_MODEL"), "gemini-3.1-flash-lite", "gemini-flash-lite-latest", "gemini-2.5-flash-lite", "gemini-flash-latest"].filter(Boolean) as string[];
  let last: Record<string, unknown> = {};
  for (const vm of models) {
    const r = await identifyWith(key, vm, title, imgs);
    if (!("error" in r)) return { ...r, _modele: vm };
    last = r;
    if (!/ 503 | 429 | 404 /.test(` ${String(r.error)} `)) break;
  }
  return last;
}
async function identifyWith(key: string, vm: string, title: string, imgs: { data: string; mime: string }[]): Promise<Record<string, unknown>> {
  const res = await fetch(`${API}/${vm}:generateContent`, {
    method: "POST", headers: { "Content-Type": "application/json", "x-goog-api-key": key },
    body: JSON.stringify({
      contents: [{ role: "user", parts: [
        { text: `Identifie précisément ce produit vendu sur une marketplace. Titre donné par le vendeur : « ${title} ». Réponds en JSON : {"marque":"","modele":"" (modèle exact, ex. "iPhone 17 Pro"),"type":"" (ex. smartphone),"capacite":"","couleur":"","reference":"" (référence fabricant si visible),"confiance":0-1}. Utilise "" si inconnu.` },
        ...imgs.map((i) => ({ inline_data: { mime_type: i.mime, data: i.data } })),
      ] }],
      generationConfig: { responseMimeType: "application/json", temperature: 0 },
    }),
  });
  if (!res.ok) { let m = ""; try { m = String((await res.json())?.error?.message ?? "").slice(0, 160); } catch { /* ignore */ } return { error: `Gemini ${res.status} ${m}` }; }
  const out = await res.json();
  try { return JSON.parse(out?.candidates?.[0]?.content?.parts?.[0]?.text ?? "{}"); } catch { return { error: "réponse illisible" }; }
}
async function probe(key: string, body: { token?: string; products?: { id: string; title: string; brand: string | null; cat: string; images: string[] }[] }) {
  const { data: st } = await admin.from("image_ai_state").select("probe_token").eq("id", 1).maybeSingle();
  if (!st?.probe_token || body.token !== st.probe_token) return json({ error: "refusé" }, 403);
  const rows: Record<string, unknown>[] = [];
  const vec: Record<string, Record<string, number[]>> = {};
  const idOnly = (body as { identifyOnly?: boolean }).identifyOnly;
  for (const p of body.products ?? []) {
    const imgs = [];
    for (const u of p.images.filter((u) => /^https?:/.test(u)).slice(0, 2)) imgs.push(await loadImage(u));
    const text = `${p.title}${p.brand ? ` | marque : ${p.brand}` : ""} | catégorie : ${p.cat}`;
    const i1 = imgs[0], i2 = imgs[1] ?? imgs[0];
    if (idOnly) { rows.push({ id: p.id, title: p.title, identite: await identify(key, p.title, imgs) }); continue; }
    const v: Record<string, number[]> = {};
    v.text = await embedParts(key, [{ text }]);
    v.img1 = await embedParts(key, [{ inline_data: { mime_type: i1.mime, data: i1.data } }]);
    v.img2 = await embedParts(key, [{ inline_data: { mime_type: i2.mime, data: i2.data } }]);
    v.mix1 = await embedParts(key, [{ text }, { inline_data: { mime_type: i1.mime, data: i1.data } }]);
    v.mix2 = await embedParts(key, [{ text }, { inline_data: { mime_type: i2.mime, data: i2.data } }]);
    vec[p.id] = v;
    const ident = await identify(key, p.title, imgs);
    rows.push({ id: p.id, title: p.title, photos: imgs.length, identite: ident });
    await sleep(1500);
  }
  await admin.rpc("image_ai_log", { _model: model(), _ok: (body.products?.length ?? 0) * 5, _errors: 0, _rate_limited: 0 });
  const ids = Object.keys(vec);
  const pairs = [];
  for (let a = 0; a < ids.length; a++) {
    const A = vec[ids[a]];
    pairs.push({ a: ids[a], b: ids[a], same: true, img: cos(A.img1, A.img2), mix: cos(A.mix1, A.mix2) });
    for (let b = a + 1; b < ids.length; b++) {
      const B = vec[ids[b]];
      pairs.push({ a: ids[a], b: ids[b], same: false, img: cos(A.img1, B.img2), mix: cos(A.mix1, B.mix2), text: cos(A.text, B.text) });
    }
  }
  return json({ products: rows, pairs });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const key = Deno.env.get("GEMINI_API_KEY")?.trim() || undefined;
  let body: Record<string, unknown> = {};
  try { body = await req.json(); } catch { /* corps vide */ }
  try {
    if (body.mode === "match") return await match(req, key, body as { image_url?: string });
    if (body.mode === "probe" && key) return await probe(key, body as never);
    if (body.mode === "models" && key) {
      const { data: st } = await admin.from("image_ai_state").select("probe_token").eq("id", 1).maybeSingle();
      if (!st?.probe_token || body.token !== st.probe_token) return json({ error: "refusé" }, 403);
      const r = await fetch(`${API}?pageSize=200`, { headers: { "x-goog-api-key": key } });
      const d = await r.json();
      return json((d.models ?? []).map((m: { name: string; supportedGenerationMethods?: string[] }) => `${m.name} ${(m.supportedGenerationMethods ?? []).join(",")}`));
    }
    return json(await sweep(key));
  } catch (e) {
    console.error("[image-embed]", (e as Error).message);
    return json({ error: "Erreur interne" }, 500);
  }
});
