// Fonction Supabase « merchant-orders » : reçoit les commandes des boutiques des e-commerçants Amachia Prime
// (Shopify, WooCommerce, Webflow ou n'importe quel site / outil : PrestaShop, Wix, Zapier, Make…) et les enregistre dans leur espace, où elles partent
// automatiquement chez les livreurs si la boutique l'a choisi.
// Authentification : la clé de connexion de la boutique (amk_…), dans l'adresse (?key=) ou l'en-tête X-Amachia-Key.
// Seule l'empreinte de la clé est gardée en base ; la clé de service n'est utilisée qu'ici, côté serveur.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "content-type, x-amachia-key", "Access-Control-Allow-Methods": "GET, POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const s = (v: unknown, max = 200) => (typeof v === "string" ? v.trim().slice(0, max) : typeof v === "number" ? String(v) : "");
const join = (...p: unknown[]) => p.map((x) => s(x)).filter(Boolean).join(" ");

type Order = { external_id?: string; customer_name?: string; customer_phone?: string; district?: string; address?: string; city?: string;
  items?: string; pieces?: number; amount?: string | number; already_paid?: boolean; note?: string; raw?: unknown };
type Item = { title?: string; name?: string; quantity?: number };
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
    already_paid: o.financial_status === "paid", note: s(o.note, 300), raw: { id: o.id, name: o.name, financial_status: o.financial_status },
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
    raw: { id: o.id, number: o.number, status: o.status, payment_method: o.payment_method },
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
    amount: money(o.customerPaid?.value ?? o.totals?.total?.value), already_paid: true, note: s(o.comment, 300), raw: { orderId: o.orderId, status: o.status },
  };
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
  if (shopify && (body.test === true || String(body.id) === "820982911946154508" || body.email === "jon@example.com")) return note("test");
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
