// Fonction Supabase « merchant-orders » : reçoit les commandes des boutiques des e-commerçants Amachia Prime
// (Shopify, WooCommerce, Webflow ou n'importe quel site / outil : PrestaShop, Wix, Zapier, Make…) et les enregistre dans leur espace,
// où elles attendent que l'e-commerçant ait appelé le client et appuyé sur « Commande confirmée » avant de partir chez les livreurs.
// Synchronise aussi les produits des boutiques (webhooks produits, ou lecture du catalogue public Shopify / WooCommerce).
// Authentification : la clé de connexion de la boutique (amk_…), dans l'adresse (?key=) ou l'en-tête X-Amachia-Key.
// Seule l'empreinte de la clé est gardée en base ; la clé de service n'est utilisée qu'ici, côté serveur.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type, x-amachia-key", "Access-Control-Allow-Methods": "GET, POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const s = (v: unknown, max = 200) => (typeof v === "string" ? v.trim().slice(0, max) : typeof v === "number" ? String(v) : "");
const join = (...p: unknown[]) => p.map((x) => s(x)).filter(Boolean).join(" ");

type Order = { external_id?: string; customer_name?: string; customer_phone?: string; district?: string; address?: string; city?: string;
  items?: string; pieces?: number; amount?: string | number; already_paid?: boolean; note?: string; raw?: unknown; lines?: Line[] };
type Line = { name: string; qty: number; price?: number; variant?: string };
type Item = { title?: string; name?: string; quantity?: number };
// deno-lint-ignore no-explicit-any
const linesOf = (li: any[] = [], f: (i: any) => Line) => (Array.isArray(li) ? li.slice(0, 50).map(f) : []);
const strip = (h: unknown, max = 300) => s(String(h ?? "").replace(/<[^>]*>/g, " ").replace(/&nbsp;/g, " ").replace(/&amp;/g, "&").replace(/\s+/g, " "), max);
const itemsText = (li: Item[] = []) => li.map((i) => `${i.quantity ?? 1} × ${s(i.title ?? i.name, 60)}`).join(", ").slice(0, 200);
const qty = (li: Item[] = []) => Math.max(1, Math.min(200, li.reduce((a, i) => a + (Number(i.quantity) || 1), 0)));
const money = (v: unknown) => Math.round(Number(String(v ?? "").replace(/[^\d.]/g, "")) || 0);

// Shopify : webhook « Création de commande » (Paramètres → Notifications → Webhooks)
// deno-lint-ignore no-explicit-any
function fromShopify(o: any): Order {
  const a = o.shipping_address ?? o.billing_address ?? {};
  return {
    external_id: s(o.name || o.id, 120), customer_name: s(a.name || join(a.first_name, a.last_name) || join(o.customer?.first_name, o.customer?.last_name), 80),
    customer_phone: s(a.phone || o.phone || o.customer?.phone, 30), district: join(a.address2, a.city), address: join(a.address1, a.address2), city: s(a.city, 60),
    items: itemsText(o.line_items), pieces: qty(o.line_items), amount: money(o.total_outstanding ?? o.total_price),
    already_paid: o.financial_status === "paid", note: s(o.note, 300),
    lines: linesOf(o.line_items, (i) => ({ name: s(i.title ?? i.name, 100), qty: Number(i.quantity) || 1, price: money(i.price), variant: s(i.variant_title, 80) })),
    raw: { id: o.id, name: o.name, financial_status: o.financial_status, email: s(o.email ?? o.contact_email, 120), total: s(o.total_price, 20), currency: s(o.currency, 8),
      payment: s((o.payment_gateway_names ?? [])[0], 60), shipping: s(o.shipping_lines?.[0]?.title, 80), city: s(a.city, 60), country: s(a.country, 60) },
  };
}

// WooCommerce : webhook « Commande créée » (WooCommerce → Réglages → Avancé → Webhooks)
// deno-lint-ignore no-explicit-any
function fromWoo(o: any): Order {
  const a = o.shipping?.address_1 ? o.shipping : o.billing ?? {};
  const paid = !!o.date_paid && o.payment_method !== "cod";
  return {
    external_id: s(o.number || o.id, 120), customer_name: join(a.first_name, a.last_name), customer_phone: s(a.phone || o.billing?.phone, 30),
    district: join(a.address_2, a.city), address: join(a.address_1, a.address_2), city: s(a.city, 60),
    items: itemsText(o.line_items), pieces: qty(o.line_items), amount: money(o.total), already_paid: paid, note: s(o.customer_note, 300),
    lines: linesOf(o.line_items, (i) => ({ name: s(i.name, 100), qty: Number(i.quantity) || 1, price: money(i.price ?? i.total) })),
    raw: { id: o.id, number: o.number, status: o.status, payment_method: o.payment_method, payment: s(o.payment_method_title, 60), email: s(o.billing?.email, 120),
      total: s(o.total, 20), currency: s(o.currency, 8), shipping: s(o.shipping_lines?.[0]?.method_title, 80), city: s(a.city, 60) },
  };
}

// Webflow : webhook « Ecomm New Order » (Paramètres du site → Apps et intégrations → Webhooks). Paiement en ligne : déjà payé.
// deno-lint-ignore no-explicit-any
function fromWebflow(o: any): Order {
  const a = o.shippingAddress ?? o.billingAddress ?? {};
  // deno-lint-ignore no-explicit-any
  const li = (o.purchasedItems ?? []).map((i: any) => ({ title: i.productName ?? i.variantName, quantity: i.count }));
  return {
    external_id: s(o.orderId, 120), customer_name: s(a.addressee || o.customerInfo?.fullName, 80), customer_phone: s(o.customerInfo?.phone ?? a.phone, 30),
    district: join(a.line2, a.city), address: join(a.line1, a.line2), city: s(a.city, 60), items: itemsText(li), pieces: qty(li),
    amount: money(o.customerPaid?.value ?? o.totals?.total?.value), already_paid: true, note: s(o.comment, 300),
    lines: linesOf(o.purchasedItems, (i) => ({ name: s(i.productName, 100), qty: Number(i.count) || 1, price: money(i.variantPrice?.value), variant: s(i.variantName, 80) })),
    raw: { orderId: o.orderId, status: o.status, email: s(o.customerInfo?.email, 120), payment: "Paiement en ligne", city: s(a.city, 60) },
  };
}

// ---------------------------------------------------------------- Produits des boutiques connectées
type Product = { external_id: string; name: string; price: number; description?: string; photo?: string; url?: string; active?: boolean };
// deno-lint-ignore no-explicit-any
function productShopify(p: any, host: string): Product {
  // deno-lint-ignore no-explicit-any
  const prices = (p.variants ?? []).map((v: any) => Number(v.price)).filter((n: number) => n >= 0);
  return { external_id: String(p.id), name: s(p.title, 80), price: Math.round(prices.length ? Math.min(...prices) : 0), description: strip(p.body_html),
    photo: s(p.image?.src ?? p.images?.[0]?.src, 600), url: host && p.handle ? `https://${host}/products/${p.handle}` : undefined,
    active: p.status ? p.status === "active" && p.published_at != null : true };
}
// WooCommerce : webhook (API REST, prix « 12500 ») ou boutique publique (Store API, prix en plus petite unité)
// deno-lint-ignore no-explicit-any
function productWoo(p: any): Product {
  const price = p.prices ? Number(p.prices.price) / 10 ** Number(p.prices.currency_minor_unit ?? 0) : Number(p.price);
  return { external_id: String(p.id), name: strip(p.name, 80), price: Math.round(price || 0), description: strip(p.short_description || p.description),
    photo: s(p.images?.[0]?.src, 600), url: s(p.permalink, 600) || undefined, active: p.status ? p.status === "publish" && p.catalog_visibility !== "hidden" : true };
}

// Adresse d'une boutique à lire : nom de domaine public uniquement (jamais une adresse IP ni un nom interne)
const safeHost = (h: string) => {
  const x = h.trim().toLowerCase().replace(/^https?:\/\//, "").replace(/\/.*$/, "");
  if (!/^(?!-)[a-z0-9-]+(\.[a-z0-9-]+)+$/.test(x) || /^\d+(\.\d+)+$/.test(x) || /(^|\.)(localhost|local|internal|supabase\.co|supabase\.in)$/.test(x)) return null;
  return x;
};
async function getJson(url: string): Promise<{ ok: boolean; status: number; data?: unknown; html?: boolean }> {
  const r = await fetch(url, { headers: { Accept: "application/json", "User-Agent": "AmachiaPrime-Sync/1.0" }, redirect: "follow", signal: AbortSignal.timeout(15000) });
  const final = safeHost(new URL(r.url).hostname);
  if (!final) return { ok: false, status: 400 };
  const ct = r.headers.get("content-type") ?? "";
  if (!r.ok || !ct.includes("json")) { await r.body?.cancel(); return { ok: false, status: r.status, html: ct.includes("html") }; }
  return { ok: true, status: r.status, data: await r.json() };
}
// Produits visibles sur la boutique (pages publiques Shopify / WooCommerce)
async function pullProducts(platform: string, host: string): Promise<{ products?: Product[]; error?: string }> {
  const out: Product[] = [];
  if (platform === "shopify") {
    for (let page = 1; page <= 8; page++) {
      const r = await getJson(`https://${host}/products.json?limit=250&page=${page}`);
      if (!r.ok) return { error: r.status === 401 || r.status === 403 || r.html ? "Boutique protégée par un mot de passe (ou fermée) : retirez le mot de passe de la boutique en ligne, ou ajoutez les webhooks produits." : `Boutique injoignable (${r.status}).` };
      // deno-lint-ignore no-explicit-any
      const list = ((r.data as any)?.products ?? []) as any[];
      out.push(...list.map((p) => productShopify(p, host)));
      if (list.length < 250) break;
    }
    return { products: out };
  }
  if (platform === "woocommerce") {
    for (let page = 1; page <= 10; page++) {
      const r = await getJson(`https://${host}/wp-json/wc/store/v1/products?per_page=100&page=${page}`);
      if (!r.ok) return { error: page === 1 ? `Catalogue WooCommerce introuvable (${r.status}) : vérifiez l'adresse du site.` : undefined, products: page > 1 ? out : undefined };
      // deno-lint-ignore no-explicit-any
      const list = (Array.isArray(r.data) ? r.data : []) as any[];
      out.push(...list.map(productWoo));
      if (list.length < 100) break;
    }
    return { products: out };
  }
  return { error: "Synchronisation directe disponible pour Shopify et WooCommerce. Pour cette plateforme, ajoutez vos produits dans « Mes produits »." };
}

// Format libre (API, Zapier, Make, formulaire…) : mêmes noms de champs que l'import de l'espace e-commerçant
// deno-lint-ignore no-explicit-any
function fromGeneric(o: any): Order {
  return {
    external_id: s(o.external_id ?? o.order_id ?? o.reference, 120), customer_name: s(o.customer_name ?? o.name, 80), customer_phone: s(o.customer_phone ?? o.phone, 30),
    district: s(o.district ?? o.quartier, 80), address: s(o.address ?? o.adresse, 200), city: s(o.city ?? o.ville, 60), items: s(o.items ?? o.articles, 200),
    pieces: Number(o.pieces) || 1, amount: money(o.amount ?? o.montant), already_paid: o.already_paid === true || o.already_paid === "true" || o.deja_paye === true,
    note: s(o.note, 300), raw: { reference: o.external_id ?? o.order_id ?? o.reference ?? null },
  };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  // ouverture de l'adresse dans un navigateur : simple message (rien n'est enregistré)
  if (req.method === "GET") return json({ ok: true, message: "Adresse de connexion Amachia Prime active. Collez-la dans le webhook « Création de commande » de votre boutique." });
  if (req.method !== "POST") return json({ ok: false, error: "Envoyez les commandes en POST (JSON)." }, 405);

  // Synchronisation des produits demandée depuis l'espace e-commerçant (session de l'e-commerçant obligatoire)
  const auth = req.headers.get("authorization") ?? "";
  if (!new URL(req.url).searchParams.get("key") && !req.headers.get("x-amachia-key") && auth.startsWith("Bearer ")) {
    // deno-lint-ignore no-explicit-any
    const b: any = await req.json().catch(() => ({}));
    if (b?.action !== "sync" || typeof b.connection_id !== "string" || !/^[0-9a-f-]{36}$/i.test(b.connection_id)) return json({ ok: false, error: "Demande invalide." }, 400);
    const { data: u } = await admin.auth.getUser(auth.slice(7));
    if (!u?.user) return json({ ok: false, error: "Session expirée : reconnectez-vous." }, 401);
    const { data: c } = await admin.rpc("merchant_connection_for_sync", { _conn: b.connection_id, _uid: u.user.id });
    if (!c) return json({ ok: false, error: "Connexion introuvable." }, 404);
    const host = safeHost(String((c as { host?: string }).host ?? ""));
    if (!host) return json({ ok: false, error: "Indiquez l'adresse de la boutique (Renommer → Adresse de la boutique)." }, 400);
    let res: { products?: Product[]; error?: string };
    try { res = await pullProducts((c as { platform: string }).platform, host); } catch { res = { error: "Boutique injoignable pour le moment." }; }
    if (!res.products) {
      await admin.rpc("merchant_sync_error", { _conn: b.connection_id, _error: res.error ?? "Synchronisation impossible." });
      return json({ ok: false, error: res.error ?? "Synchronisation impossible." });
    }
    const { data, error } = await admin.rpc("merchant_product_sync", { _conn: b.connection_id, _products: res.products, _deleted: [], _full: true });
    if (error) return json({ ok: false, error: "Erreur du serveur Amachia." }, 500);
    return json(data);
  }

  const key = new URL(req.url).searchParams.get("key") ?? req.headers.get("x-amachia-key") ?? "";
  if (!/^amk_[0-9a-f]{48}$/.test(key)) return json({ ok: false, error: "Clé de connexion manquante ou invalide." }, 401);
  // deno-lint-ignore no-explicit-any
  const body: any = await req.json().catch(() => null);
  if (!body || typeof body !== "object") return json({ ok: false, error: "Corps JSON invalide." }, 400);

  const shopify = req.headers.get("x-shopify-topic"), woo = req.headers.get("x-wc-webhook-topic");
  const webflow = typeof body.triggerType === "string" ? body.triggerType : null;
  // domaine de la boutique annoncé par la plateforme (affiché dans « Boutiques connectées »)
  const domain = s(req.headers.get("x-shopify-shop-domain") ?? req.headers.get("x-wc-webhook-source") ?? body.site ?? "", 120).replace(/^https?:\/\//, "").replace(/\/$/, "");
  const note = async (kind: string) => {
    const { data, error } = await admin.rpc("merchant_ingest_v2", { _key: key, _source: "api", _o: {}, _meta: { kind, shop_domain: domain } });
    if (error) return json({ ok: false, error: "Erreur du serveur Amachia." }, 500);
    return json(data, (data as { ok?: boolean })?.ok === false ? 401 : 200);
  };
  // WooCommerce envoie un « ping » à la création du webhook ; Shopify, une commande d'exemple avec « Envoyer une notification test »
  if (woo == null && "webhook_id" in body && Object.keys(body).length <= 2) return note("ping");
  if (shopify && (body.test === true || String(body.id) === "820982911946154508" || String(body.id) === "632910392" || body.email === "jon@example.com")) return note("test");
  // produits créés / modifiés / supprimés sur la boutique : mis à jour dans l'espace en temps réel
  const product = async (list: Product[], deleted: string[]) => {
    const { data, error } = await admin.rpc("merchant_product_sync_key", { _key: key, _products: list, _deleted: deleted, _meta: { shop_domain: domain } });
    if (error) return json({ ok: false, error: "Erreur du serveur Amachia." }, 500);
    return json(data, (data as { ok?: boolean })?.ok === false ? 401 : 200);
  };
  if (shopify === "products/create" || shopify === "products/update") return product([productShopify(body, domain)], []);
  if (shopify === "products/delete") return product([], [String(body.id)]);
  if (woo === "product.created" || woo === "product.updated" || woo === "product.restored") return product([productWoo(body)], []);
  if (woo === "product.deleted") return product([], [String(body.id)]);
  if (shopify && shopify !== "orders/create") return note("ignore");
  if (woo && woo !== "order.created") return note("ignore");
  if (webflow && webflow !== "ecomm_new_order") return note("ignore");

  const source = shopify ? "shopify" : woo ? "woocommerce" : "api";
  const list = source === "api" && !webflow && Array.isArray(body.orders) ? body.orders.slice(0, 100) : [webflow ? body.payload ?? {} : body];
  const results = [];
  for (const raw of list) {
    const order = source === "shopify" ? fromShopify(raw) : source === "woocommerce" ? fromWoo(raw) : webflow ? fromWebflow(raw) : fromGeneric(raw);
    const { data, error } = await admin.rpc("merchant_ingest_v2", { _key: key, _source: source, _o: order, _meta: { kind: "commande", shop_domain: domain } });
    if (error) results.push({ ok: false, error: "Erreur du serveur Amachia." });
    else results.push(data);
  }
  const bad = results.find((r) => (r as { ok?: boolean }).ok === false && /Clé/.test(String((r as { error?: string }).error)));
  if (bad) return json(bad, 401);
  return json(list.length === 1 ? results[0] : { ok: true, results });
});
