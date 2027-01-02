// Fonction « meta-capi » : envoie en temps réel au pixel Facebook de chaque vendeur ce qui se passe sur Amachia
// (API Conversions de Meta, côté serveur). Appelée par le site client, uniquement si le visiteur a accepté
// les cookies « marketing ».
//  POST {event:"ViewContent"|"AddToCart", product_id, url, fbc?, fbp?, visitor?}
//  POST {event:"InitiateCheckout", items:[{product_id, quantity, price}], url, fbc?, fbp?, visitor?}
//  POST {event:"Purchase", order_number, url, fbc?, fbp?, visitor?}      (une seule fois par commande)
// Les données du client (e-mail, téléphone, nom, ville) sont hachées en SHA-256 avant envoi, comme l'exige Meta.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const FB = "https://graph.facebook.com/v21.0";
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

async function sha(v: string | null | undefined) {
  const s = String(v ?? "").trim().toLowerCase();
  if (!s) return undefined;
  const h = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return Array.from(new Uint8Array(h)).map((b) => b.toString(16).padStart(2, "0")).join("");
}
const norm = (s: string) => s.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase().replace(/[^a-z]/g, "");

// pixel + jeton de chaque boutique (gardé 5 minutes en mémoire)
const cache = new Map<string, { at: number; v: { pixel: string; token: string } | null }>();
async function pixelOf(sellerId: string) {
  const c = cache.get(sellerId);
  if (c && Date.now() - c.at < 300_000) return c.v;
  const { data: s } = await db.from("sellers").select("owner_id").eq("id", sellerId).maybeSingle();
  let v: { pixel: string; token: string } | null = null;
  if (s?.owner_id) {
    const { data: conn } = await db.from("seller_ad_connections").select("pixel_id, access_token").eq("owner_id", s.owner_id).eq("provider", "facebook").eq("status", "connected").order("updated_at", { ascending: false }).limit(1).maybeSingle();
    if (conn?.pixel_id && conn.access_token) v = { pixel: conn.pixel_id, token: conn.access_token };
  }
  cache.set(sellerId, { at: Date.now(), v });
  return v;
}

// Sécurité : n'accepter que les appels venant d'Amachia (site ou app), et limiter les envois par IP (anti-spam d'événements).
const ORIGIN_OK = /(^https:\/\/(www\.)?amachia\.com$)|(\.vercel\.app$)|(^https?:\/\/localhost)|(^capacitor:\/\/)|(^ionic:\/\/)/i;
function originAllowed(req: Request): boolean {
  const o = req.headers.get("origin") ?? "";
  const ref = req.headers.get("referer") ?? "";
  if (!o && !ref) return true; // app native / webview : pas d'origine
  if (o && ORIGIN_OK.test(o)) return true;
  try { if (ref && ORIGIN_OK.test(new URL(ref).origin)) return true; } catch { /* referer invalide */ }
  return false;
}
const hits = new Map<string, { n: number; at: number }>();
function rateOk(ip: string): boolean {
  const now = Date.now(); const h = hits.get(ip);
  if (!h || now - h.at > 60_000) { hits.set(ip, { n: 1, at: now }); return true; }
  h.n++; return h.n <= 120; // 120 événements par minute et par IP au plus
}

let testCode = "";
async function send(sellerId: string, event: string, data: Record<string, unknown>, value: number | null) {
  const px = await pixelOf(sellerId);
  if (!px) return false;
  const params: Record<string, string> = { data: JSON.stringify([data]), access_token: px.token };
  if (testCode) params.test_event_code = testCode;
  const r = await fetch(`${FB}/${px.pixel}/events`, { method: "POST", body: new URLSearchParams(params) });
  const d = await r.json().catch(() => ({}));
  const ok = !d.error;
  // les envois de test (code TEST…) ne sont pas comptés dans les statistiques du vendeur
  if (!testCode) await db.from("meta_capi_events").insert({ seller_id: sellerId, event, value_fcfa: value, ok, error: ok ? null : String(d.error?.message ?? "erreur").slice(0, 300) });
  return ok;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const b = await req.json().catch(() => ({}));
    // code de test du Gestionnaire d'événements (onglet « Tester les événements »)
    testCode = typeof b.test_event_code === "string" && /^TEST\w{1,20}$/.test(b.test_event_code) ? b.test_event_code : "";
    const ip = (req.headers.get("x-forwarded-for") ?? "").split(",")[0].trim() || undefined;
    const ua = req.headers.get("user-agent") ?? undefined;
    // appelant hors Amachia, ou trop d'envois depuis la même adresse : on ignore en silence (aucune action, aucune donnée)
    if (!originAllowed(req)) return json({ ok: false });
    if (ip && !rateOk(ip)) return json({ ok: false, skipped: "rate" });
    const url = typeof b.url === "string" && /^https:\/\/(www\.)?amachia\.com\//.test(b.url) ? b.url : "https://amachia.com/";
    const base = {
      event_time: Math.floor(Date.now() / 1000), action_source: "website", event_source_url: url,
      user_data: {
        client_ip_address: ip, client_user_agent: ua,
        fbc: typeof b.fbc === "string" && b.fbc.startsWith("fb.") ? b.fbc.slice(0, 500) : undefined,
        fbp: typeof b.fbp === "string" && b.fbp.startsWith("fb.") ? b.fbp.slice(0, 100) : undefined,
        external_id: typeof b.visitor === "string" ? await sha(b.visitor) : undefined,
        country: await sha("cm"),
      } as Record<string, unknown>,
    };

    if (b.event === "ViewContent" || b.event === "AddToCart") {
      if (!UUID.test(String(b.product_id))) return json({ ok: false });
      const { data: p } = await db.from("products").select("id, seller_id, title, price_fcfa, category_slug, is_published").eq("id", b.product_id).maybeSingle();
      if (!p?.is_published || !p.seller_id) return json({ ok: false });
      const ok = await send(p.seller_id, b.event, { ...base, event_name: b.event, event_id: `${b.event}-${p.id}-${b.visitor ?? ""}-${Math.floor(Date.now() / 60000)}`,
        custom_data: { currency: "XAF", value: p.price_fcfa, content_ids: [p.id], content_type: "product", content_name: p.title, content_category: p.category_slug, contents: [{ id: p.id, quantity: 1, item_price: p.price_fcfa }] } }, p.price_fcfa);
      return json({ ok });
    }

    if (b.event === "InitiateCheckout") {
      const items = (Array.isArray(b.items) ? b.items : []).filter((i: { product_id: string }) => UUID.test(String(i?.product_id))).slice(0, 50);
      if (!items.length) return json({ ok: false });
      const { data: ps } = await db.from("products").select("id, seller_id, price_fcfa").in("id", items.map((i: { product_id: string }) => i.product_id)).eq("is_published", true);
      const bySeller = new Map<string, { id: string; quantity: number; item_price: number }[]>();
      for (const p of ps ?? []) {
        const it = items.find((i: { product_id: string }) => i.product_id === p.id);
        const arr = bySeller.get(p.seller_id) ?? [];
        arr.push({ id: p.id, quantity: Math.max(1, Number(it?.quantity) || 1), item_price: p.price_fcfa });
        bySeller.set(p.seller_id, arr);
      }
      await Promise.all([...bySeller].map(([sid, contents]) => {
        const value = contents.reduce((s, c) => s + c.item_price * c.quantity, 0);
        return send(sid, "InitiateCheckout", { ...base, event_name: "InitiateCheckout", event_id: `InitiateCheckout-${sid}-${b.visitor ?? ""}-${Math.floor(Date.now() / 600000)}`,
          custom_data: { currency: "XAF", value, content_ids: contents.map((c) => c.id), contents, content_type: "product", num_items: contents.reduce((s, c) => s + c.quantity, 0) } }, value);
      }));
      return json({ ok: true });
    }

    if (b.event === "Purchase") {
      const { data: o } = await db.from("orders").select("id, order_number, user_id, full_name, contact_phone, contact_email, city, created_at, meta_capi_sent_at")
        .eq("order_number", String(b.order_number ?? "")).maybeSingle();
      // seulement une commande récente, et une seule fois
      if (!o || o.meta_capi_sent_at || Date.now() - new Date(o.created_at).getTime() > 2 * 3600_000) return json({ ok: false });
      await db.from("orders").update({ meta_capi_sent_at: new Date().toISOString() }).eq("id", o.id).is("meta_capi_sent_at", null);
      const { data: lines } = await db.from("order_items").select("product_id, seller_id, unit_price_fcfa, quantity, discount_fcfa, superseded").eq("order_id", o.id);
      const parts = String(o.full_name ?? "").trim().split(/\s+/);
      const phone = String(o.contact_phone ?? "").replace(/\D/g, "");
      const user = { ...base.user_data,
        em: await sha(o.contact_email), ph: phone ? await sha(phone.length === 9 ? `237${phone}` : phone) : undefined,
        fn: parts[0] ? await sha(norm(parts[0])) : undefined, ln: parts.length > 1 ? await sha(norm(parts.slice(1).join(""))) : undefined,
        ct: o.city ? await sha(norm(o.city)) : undefined,
        external_id: o.user_id ? await sha(o.user_id) : base.user_data.external_id,
      };
      const bySeller = new Map<string, { id: string; quantity: number; item_price: number }[]>();
      for (const l of lines ?? []) {
        if (!l.seller_id || l.superseded) continue;
        const arr = bySeller.get(l.seller_id) ?? [];
        arr.push({ id: l.product_id, quantity: l.quantity ?? 1, item_price: l.unit_price_fcfa });
        bySeller.set(l.seller_id, arr);
      }
      await Promise.all([...bySeller].map(([sid, contents]) => {
        const value = (lines ?? []).filter((l) => l.seller_id === sid && !l.superseded).reduce((s, l) => s + l.unit_price_fcfa * (l.quantity ?? 1) - (l.discount_fcfa ?? 0), 0);
        return send(sid, "Purchase", { ...base, user_data: user, event_name: "Purchase", event_id: `Purchase-${o.order_number}-${sid}`,
          custom_data: { currency: "XAF", value, order_id: o.order_number, content_ids: contents.map((c) => c.id), contents, content_type: "product", num_items: contents.reduce((s, c) => s + c.quantity, 0) } }, value);
      }));
      return json({ ok: true });
    }
    return json({ ok: false, error: "Événement inconnu." }, 400);
  } catch (e) {
    return json({ ok: false, error: String((e as Error).message ?? e) }, 500);
  }
});
