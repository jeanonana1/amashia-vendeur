// Fonction « meta-catalog » : catalogue Facebook / Instagram automatique de chaque vendeur.
//  GET  /meta-catalog/feed/{jeton}.csv   → flux produits du vendeur au format Meta (lu chaque jour par Facebook)
//  GET  /meta-catalog/img/{chemin}.jpg   → photo produit convertie en JPEG (Facebook refuse souvent le WebP)
//  POST {action:"setup", business_id?}   → crée le catalogue dans le portefeuille business du vendeur,
//                                          y branche le flux quotidien et le pixel
//  POST {action:"sync"}                   → mise à jour immédiate du catalogue
//  POST {action:"stats"}                  → nombre de produits dans le catalogue + dernier envoi
//  POST {action:"disconnect"}             → arrête le lien côté Amachia (le catalogue reste chez Meta)
// Utilise le jeton Facebook enregistré par « ads-oauth » (autorisation catalog_management).
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import decodeWebp, { init as initWebp } from "https://esm.sh/@jsquash/webp@1.4.0/decode";
import encodeJpeg, { init as initJpeg } from "https://esm.sh/@jsquash/jpeg@1.4.0/encode";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const db = createClient(URL_, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const FB = "https://graph.facebook.com/v21.0";
const SITE = "https://amachia.com";
const FN = `${URL_}/functions/v1/meta-catalog`;
const STORE = `${URL_}/storage/v1/object/public/`;
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info", "Access-Control-Allow-Methods": "GET, POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const RECONNECT = "Facebook n'a pas encore autorisé la gestion du catalogue : cliquez sur « Changer de compte » dans la carte Facebook Ads, acceptez toutes les autorisations, puis réessayez.";

// ── adresse produit identique au site client (src/lib/slug.ts + urls.ts) ──
const STOP = new Set(["le","la","les","l","un","une","des","de","du","d","et","ou","a","au","aux","en","pour","par","sur","avec","sans","dans","ce","ces","cet","cette","son","sa","ses","votre","vos","notre","nos","the","and","of","for","with","to","in","on"]);
function slugify(input: string, maxWords = 8) {
  const words = String(input ?? "").normalize("NFD").replace(/[̀-ͯ]/g, "").replace(/[œŒ]/g, "oe").replace(/[æÆ]/g, "ae").replace(/ß/g, "ss")
    .toLowerCase().replace(/['’`]/g, " ").replace(/[^a-z0-9]+/g, " ").trim().split(/\s+/).filter(Boolean);
  const kept = words.filter((w) => !STOP.has(w));
  return (kept.length ? kept : words).slice(0, maxWords).join("-") || "produit";
}
const productUrl = (p: { id: string; title: string; ref_no: number | null }) =>
  (p.ref_no ? `${SITE}/${slugify(p.title)}/p/${p.ref_no}` : `${SITE}/product/${p.id}`) + "?utm_source=facebook&utm_medium=paid&utm_campaign=catalogue";

// photo : les JPEG/PNG sont donnés tels quels, les autres passent par la conversion JPEG
function imageUrl(u: string) {
  if (!/^https?:\/\//.test(u)) return null;
  if (/\.(jpe?g|png)(\?|$)/i.test(u)) return u;
  if (!u.startsWith(STORE)) return u;
  const path = u.slice(STORE.length).split("?")[0];
  const b64 = btoa(unescape(encodeURIComponent(path))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  return `${FN}/img/${b64}.jpg`;
}
const strip = (h: string) => String(h ?? "").replace(/<br\s*\/?>|<\/(p|li|div|h\d)>/gi, "\n").replace(/<[^>]+>/g, " ")
  .replace(/&nbsp;/g, " ").replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&#39;|&apos;/g, "'").replace(/&quot;/g, '"')
  .replace(/[ \t]+/g, " ").replace(/\n\s*\n+/g, "\n").trim();
const csv = (v: unknown) => `"${String(v ?? "").replace(/"/g, '""')}"`;
const COND: Record<string, string> = { neuf: "new", reconditionne: "refurbished", "reconditionné": "refurbished", occasion: "used" };

async function feed(token: string) {
  const { data: link } = await db.from("seller_meta_catalogs").select("owner_id").eq("feed_token", token).maybeSingle();
  if (!link) return new Response("Flux introuvable", { status: 404 });
  const { data: sel } = await db.from("sellers").select("id,name").eq("owner_id", link.owner_id);
  const ids = (sel ?? []).map((x: { id: string }) => x.id);
  const { data: rows } = ids.length ? await db.from("products").select("id,title,description,brand,price_fcfa,original_price_fcfa,stock,images,condition,ref_no,category_slug,subcategory_slug,ean")
    .in("seller_id", ids).eq("is_published", true).limit(5000) : { data: [] as never[] };
  const shop = (sel?.[0] as { name?: string } | undefined)?.name || "Amachia";
  const head = ["id", "title", "description", "availability", "condition", "price", "sale_price", "link", "image_link", "additional_image_link", "brand", "product_type", "inventory", "gtin"];
  const lines = [head.join(",")];
  for (const p of rows ?? []) {
    const imgs = (Array.isArray(p.images) ? p.images : []).map((u: string) => imageUrl(u)).filter(Boolean) as string[];
    if (!imgs.length || !p.price_fcfa) continue;
    const promo = p.original_price_fcfa && p.original_price_fcfa > p.price_fcfa;
    const desc = strip(p.description) || p.title;
    lines.push([
      p.id, String(p.title).slice(0, 200), desc.slice(0, 9999),
      (p.stock ?? 0) > 0 ? "in stock" : "out of stock", COND[String(p.condition ?? "neuf").toLowerCase()] ?? "new",
      `${promo ? p.original_price_fcfa : p.price_fcfa} XAF`, promo ? `${p.price_fcfa} XAF` : "",
      productUrl(p), imgs[0], imgs.slice(1, 10).join(","), p.brand || shop,
      [p.category_slug, p.subcategory_slug].filter(Boolean).join(" > "), Math.max(0, p.stock ?? 0), p.ean ?? "",
    ].map(csv).join(","));
  }
  return new Response(lines.join("\n"), { headers: { ...cors, "Content-Type": "text/csv; charset=utf-8", "Cache-Control": "public, max-age=900" } });
}

let codecs: Promise<void> | null = null;
const loadCodecs = () => codecs ??= (async () => {
  const [w, j] = await Promise.all([
    fetch("https://cdn.jsdelivr.net/npm/@jsquash/webp@1.4.0/codec/dec/webp_dec.wasm").then((r) => r.arrayBuffer()).then((b) => WebAssembly.compile(b)),
    fetch("https://cdn.jsdelivr.net/npm/@jsquash/jpeg@1.4.0/codec/enc/mozjpeg_enc.wasm").then((r) => r.arrayBuffer()).then((b) => WebAssembly.compile(b)),
  ]);
  await initWebp(w); await initJpeg(j);
})();

async function image(b64: string) {
  let path: string;
  try { path = decodeURIComponent(escape(atob(b64.replace(/-/g, "+").replace(/_/g, "/")))); } catch { return new Response("Image invalide", { status: 400 }); }
  if (!/^[\w-]+\/[\w./ -]+$/.test(path) || path.includes("..")) return new Response("Image invalide", { status: 400 });
  const key = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-1", new TextEncoder().encode(path)))).map((b) => b.toString(16).padStart(2, "0")).join("") + ".jpg";
  const headers = { ...cors, "Content-Type": "image/jpeg", "Cache-Control": "public, max-age=2592000, immutable" };
  const cached = await fetch(`${STORE}catalog-images/${key}`);
  if (cached.ok) return new Response(cached.body, { headers });
  const src = await fetch(STORE + path.split("/").map(encodeURIComponent).join("/"));
  if (!src.ok) return new Response("Image introuvable", { status: 404 });
  const type = src.headers.get("content-type") ?? "";
  const bytes = new Uint8Array(await src.arrayBuffer());
  if (/jpe?g|png/.test(type)) return new Response(bytes, { headers: { ...headers, "Content-Type": type } });
  await loadCodecs();
  const jpg = new Uint8Array(await encodeJpeg(await decodeWebp(bytes.buffer), { quality: 85 }));
  await db.storage.from("catalog-images").upload(key, jpg, { contentType: "image/jpeg", upsert: true });
  return new Response(jpg, { headers });
}

async function graph(method: "GET" | "POST", path: string, token: string, params: Record<string, string> = {}) {
  const body = new URLSearchParams({ ...params, access_token: token });
  const r = method === "GET" ? await fetch(`${FB}${path}${path.includes("?") ? "&" : "?"}${body}`) : await fetch(`${FB}${path}`, { method, body });
  const d = await r.json();
  if (d.error) {
    const e = new Error(d.error.error_user_msg || d.error.message || "Erreur Facebook") as Error & { code?: number };
    e.code = d.error.code; throw e;
  }
  return d;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const url = new URL(req.url);
  const f = url.pathname.match(/meta-catalog\/feed\/([a-f0-9]{20,})\.csv$/);
  if (f) return feed(f[1]);
  const im = url.pathname.match(/meta-catalog\/img\/([A-Za-z0-9_-]+)\.jpg$/);
  if (im) { try { return await image(im[1]); } catch (e) { return new Response(String((e as Error).message), { status: 500 }); } }

  try {
    const auth = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
    const { data: u } = await db.auth.getUser(auth);
    if (!u?.user) return json({ error: "Connectez-vous à votre espace vendeur." }, 401);
    const uid = u.user.id;
    const body = await req.json().catch(() => ({}));
    await db.from("seller_meta_catalogs").upsert({ owner_id: uid }, { onConflict: "owner_id", ignoreDuplicates: true });
    const { data: cat } = await db.from("seller_meta_catalogs").select("*").eq("owner_id", uid).single();
    const feedUrl = `${FN}/feed/${cat.feed_token}.csv`;
    const save = (v: Record<string, unknown>) => db.from("seller_meta_catalogs").update({ ...v, updated_at: new Date().toISOString() }).eq("owner_id", uid);

    if (body.action === "disconnect") {
      await save({ status: "off", catalog_id: null, catalog_name: null, feed_id: null, business_id: null, business_name: null, pixel_linked: false, last_error: null });
      return json({ ok: true });
    }

    const { data: conn } = await db.from("seller_ad_connections").select("access_token, pixel_id, status").eq("owner_id", uid).eq("provider", "facebook").eq("status", "connected").order("updated_at", { ascending: false }).limit(1).maybeSingle();
    if (!conn?.access_token) return json({ error: "Connectez d'abord votre compte Facebook Ads (carte ci-dessus)." }, 400);
    const tk = conn.access_token as string;

    try {
      if (body.action === "setup") {
        // 1. portefeuille business du vendeur
        const biz = (await graph("GET", "/me/businesses?fields=id,name&limit=50", tk)).data ?? [];
        if (!biz.length) return json({ error: "Aucun portefeuille business sur ce compte Facebook. Créez-en un gratuitement sur business.facebook.com, puis réessayez." }, 400);
        const chosen = biz.find((b: { id: string }) => b.id === body.business_id) ?? (biz.length === 1 ? biz[0] : null);
        if (!chosen) return json({ choose: biz });
        // 2. catalogue (réutilisé s'il existe encore)
        let catalogId = cat.business_id === chosen.id ? cat.catalog_id : null;
        if (catalogId) { try { await graph("GET", `/${catalogId}?fields=id`, tk); } catch { catalogId = null; } }
        const { data: shopRow } = await db.from("sellers").select("name").eq("owner_id", uid).limit(1).maybeSingle();
        const name = `Amachia - ${(shopRow as { name?: string } | null)?.name || "Ma boutique"}`;
        if (!catalogId) catalogId = (await graph("POST", `/${chosen.id}/owned_product_catalogs`, tk, { name })).id;
        // 3. flux lu chaque jour par Facebook + premier envoi immédiat
        let feedId = cat.catalog_id === catalogId ? cat.feed_id : null;
        if (!feedId) feedId = (await graph("POST", `/${catalogId}/product_feeds`, tk, { name: "Produits Amachia (automatique)", schedule: JSON.stringify({ interval: "DAILY", url: feedUrl, hour: "4" }) })).id;
        await graph("POST", `/${feedId}/uploads`, tk, { url: feedUrl });
        // 4. pixel relié au catalogue (publicités dynamiques)
        let pixelLinked = false;
        if (conn.pixel_id) { try { await graph("POST", `/${catalogId}/external_event_sources`, tk, { external_event_sources: JSON.stringify([conn.pixel_id]) }); pixelLinked = true; } catch { /* pixel d'un autre portefeuille */ } }
        await save({ status: "active", business_id: chosen.id, business_name: chosen.name, catalog_id: catalogId, catalog_name: name, feed_id: feedId, pixel_linked: pixelLinked, last_upload_at: new Date().toISOString(), last_error: null });
        return json({ ok: true, catalog_id: catalogId, pixel_linked: pixelLinked });
      }
      if (!cat.feed_id || !cat.catalog_id) return json({ error: "Activez d'abord le catalogue." }, 400);
      if (body.action === "sync") {
        await graph("POST", `/${cat.feed_id}/uploads`, tk, { url: feedUrl });
        // relie aussi le pixel actuellement choisi (utile après un changement de pixel)
        let pixelLinked = cat.pixel_linked;
        if (conn.pixel_id) { try { await graph("POST", `/${cat.catalog_id}/external_event_sources`, tk, { external_event_sources: JSON.stringify([conn.pixel_id]) }); pixelLinked = true; } catch { /* pixel d'un autre portefeuille */ } }
        await save({ status: "active", pixel_linked: pixelLinked, last_upload_at: new Date().toISOString(), last_error: null });
        return json({ ok: true });
      }
      if (body.action === "stats") {
        const c = await graph("GET", `/${cat.catalog_id}?fields=product_count`, tk);
        let last = null;
        try { last = (await graph("GET", `/${cat.feed_id}/uploads?fields=end_time,num_detected_items,num_invalid_items,num_persisted_items&limit=1`, tk)).data?.[0] ?? null; } catch { /* facultatif */ }
        return json({ product_count: c.product_count ?? 0, last_upload: last });
      }
      return json({ error: "Action inconnue." }, 400);
    } catch (e) {
      const err = e as Error & { code?: number };
      const msg = err.code === 200 || err.code === 10 || /permission/i.test(err.message) ? RECONNECT : err.message;
      await save({ status: cat.catalog_id ? cat.status : "error", last_error: msg.slice(0, 300) });
      return json({ error: msg }, 400);
    }
  } catch (e) {
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
