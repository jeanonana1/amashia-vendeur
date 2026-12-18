// Fonction « wa-cart » : relances WhatsApp automatiques des paniers abandonnés (API WhatsApp Cloud de Meta).
//  POST {action:"status"}                    → l'envoi automatique est-il configuré ?
//  POST {action:"send", user_ids:[…]}         → relance immédiate de ces clients (administrateur connecté)
//  POST {action:"cron"} + en-tête x-internal-key → relance automatique (toutes les heures, si activée dans l'admin)
// WhatsApp n'autorise, pour un premier message envoyé par une entreprise, qu'un MODÈLE validé par Meta :
// le modèle (par défaut « panier_abandonne », langue « fr ») a un en-tête IMAGE (photo du produit) et 4 variables :
//   {{1}} prénom · {{2}} articles · {{3}} montant · {{4}} lien de la fiche produit
// Secrets : WHATSAPP_TOKEN, WHATSAPP_PHONE_NUMBER_ID, (WHATSAPP_TEMPLATE, WHATSAPP_TEMPLATE_LANG).
// La tâche planifiée s'authentifie avec la clé interne gardée dans le coffre-fort Supabase (comme compress-image) :
// aucune clé n'est plus écrite en clair dans la tâche planifiée.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const db = createClient(URL_, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const env = (k: string, d = "") => Deno.env.get(k) ?? d;
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info, x-amashia-page", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const configured = () => !!(env("WHATSAPP_TOKEN") && env("WHATSAPP_PHONE_NUMBER_ID"));
const fcfa = (n: number) => `${Math.round(n).toLocaleString("fr-FR").replace(/ /g, " ")} FCFA`;

type Cart = { user_id: string; name: string | null; phone: string | null; value: number; qty: number; reminders: number; last_at: string; items: { title: string; image?: string | null; ref?: number | null; id?: string }[] };

// fiche produit officielle (même adresse que le site client) et photo principale en JPEG (WhatsApp refuse le WebP)
const STOP = new Set(["le","la","les","l","un","une","des","de","du","d","et","ou","a","au","aux","en","pour","par","sur","avec","sans","dans","ce","ces","cet","cette","son","sa","ses","votre","vos","notre","nos","the","and","of","for","with","to","in","on"]);
function slugify(t: string) {
  const w = t.normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[œŒ]/g, "oe").replace(/[æÆ]/g, "ae").toLowerCase().replace(/['’`]/g, " ").replace(/[^a-z0-9]+/g, " ").trim().split(/\s+/).filter(Boolean);
  const k = w.filter((x) => !STOP.has(x));
  return (k.length ? k : w).slice(0, 8).join("-") || "produit";
}
const UTM = "utm_source=whatsapp&utm_medium=relance&utm_campaign=panier-abandonne";
const STORE = `${URL_}/storage/v1/object/public/`;
function jpeg(u?: string | null) {
  if (!u) return null;
  if (/\.(jpe?g|png)(\?|$)/i.test(u) || !u.startsWith(STORE)) return u;
  const path = u.slice(STORE.length).split("?")[0];
  return `${URL_}/functions/v1/meta-catalog/img/${btoa(unescape(encodeURIComponent(path))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")}.jpg`;
}

function intlPhone(p: string | null) {
  const d = String(p ?? "").replace(/\D/g, "");
  if (d.length === 9 && d.startsWith("6")) return `237${d}`;
  if (d.length === 12 && d.startsWith("2376")) return d;
  return null;
}

async function sendOne(c: Cart, mode: "manual" | "auto", by: string | null) {
  const to = intlPhone(c.phone);
  const first = (c.name ?? "").trim().split(/\s+/)[0] || "cher client";
  const articles = c.items.length === 1 ? `« ${c.items[0].title.slice(0, 60)} »` : `${c.qty} articles`;
  const top = c.items[0];
  const link = top?.ref ? `https://amachia.com/${slugify(top.title)}/p/${top.ref}?${UTM}` : `https://amachia.com/cart?${UTM}`;
  const vars = [first, articles, fcfa(c.value), link];
  const image = jpeg(top?.image);
  let status: "sent" | "failed" = "failed", error: string | null = null;
  if (!to) error = "Numéro de téléphone absent ou invalide";
  else {
    const r = await fetch(`https://graph.facebook.com/v21.0/${env("WHATSAPP_PHONE_NUMBER_ID")}/messages`, {
      method: "POST", headers: { Authorization: `Bearer ${env("WHATSAPP_TOKEN")}`, "Content-Type": "application/json" },
      body: JSON.stringify({ messaging_product: "whatsapp", to, type: "template", template: {
        name: env("WHATSAPP_TEMPLATE", "panier_abandonne"), language: { code: env("WHATSAPP_TEMPLATE_LANG", "fr") },
        components: [
          // en-tête « Image » du modèle : la photo principale du produit
          ...(image ? [{ type: "header", parameters: [{ type: "image", image: { link: image } }] }] : []),
          { type: "body", parameters: vars.map((text) => ({ type: "text", text })) },
        ] } }),
    });
    const d = await r.json().catch(() => ({}));
    if (r.ok && !d.error) status = "sent"; else error = String(d.error?.error_user_msg || d.error?.message || `Erreur ${r.status}`).slice(0, 300);
  }
  await db.from("cart_reminders").insert({ user_id: c.user_id, mode, phone: to, message: `Modèle ${env("WHATSAPP_TEMPLATE", "panier_abandonne")} : ${vars.join(" | ")}`, cart_value: c.value, status, error, sent_by: by });
  return { user_id: c.user_id, status, error };
}

// appels internes (tâche planifiée) : clé gardée dans le coffre-fort Supabase, vérifiée par la base
async function internalCall(req: Request): Promise<boolean> {
  const k = req.headers.get("x-internal-key") ?? "";
  if (k.length !== 64) return false;
  const { data } = await db.rpc("edge_internal_key_ok", { _k: k });
  return data === true;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const b = await req.json().catch(() => ({}));

    // relance automatique planifiée
    if (b.action === "cron") {
      if (!(await internalCall(req))) return json({ error: "Non autorisé" }, 401);
      const { data: st } = await db.from("cart_reminder_settings").select("auto_enabled, min_hours").eq("id", 1).single();
      if (!st?.auto_enabled || !configured()) return json({ skipped: "désactivé ou non configuré" });
      const hour = (new Date().getUTCHours() + 1) % 24; // heure du Cameroun
      if (hour < 8 || hour >= 20) return json({ skipped: "hors horaires (8 h – 20 h)" });
      // mêmes paniers que la page admin, lus directement (service)
      const { data: rows } = await db.rpc("cart_reminder_candidates", { _min_hours: st.min_hours });
      const list = ((rows ?? []) as Cart[]).filter((c) => c.reminders === 0).slice(0, 50);
      const res = [];
      for (const c of list) res.push(await sendOne(c, "auto", null));
      return json({ sent: res.filter((r) => r.status === "sent").length, failed: res.filter((r) => r.status === "failed").length });
    }

    // actions de l'administrateur : droits vérifiés par la base (double authentification comprise)
    const auth = req.headers.get("authorization") ?? "";
    const asUser = createClient(URL_, ANON, { global: { headers: { Authorization: auth, "x-amashia-page": req.headers.get("x-amashia-page") ?? "/relances" } }, auth: { persistSession: false } });
    const { data: overview, error: gErr } = await asUser.rpc("admin_abandoned_carts", { _min_hours: 1 });
    if (gErr) return json({ error: gErr.message }, 403);
    if (b.action === "status") return json({ configured: configured(), template: env("WHATSAPP_TEMPLATE", "panier_abandonne"), lang: env("WHATSAPP_TEMPLATE_LANG", "fr") });
    if (b.action === "send") {
      if (!configured()) return json({ error: "L'envoi automatique WhatsApp n'est pas encore configuré : utilisez le bouton « WhatsApp » (envoi manuel)." }, 400);
      const { data: u } = await asUser.auth.getUser();
      const ids = new Set((Array.isArray(b.user_ids) ? b.user_ids : []).map(String));
      const carts = ((overview as { carts: Cart[] }).carts ?? []).filter((c) => ids.has(c.user_id)).slice(0, 100);
      const res = [];
      for (const c of carts) res.push(await sendOne(c, "manual", u.user?.id ?? null));
      return json({ results: res });
    }
    return json({ error: "Action inconnue." }, 400);
  } catch (e) {
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
