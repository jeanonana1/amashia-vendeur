// Fonction « wa-cart » : relances WhatsApp automatiques des paniers abandonnés (API WhatsApp Cloud de Meta).
//  POST {action:"status"}                    → l'envoi automatique est-il configuré ?
//  POST {action:"send", user_ids:[…]}         → relance immédiate de ces clients (administrateur connecté)
//  POST {action:"cron"} + en-tête x-cron-key  → relance automatique (toutes les heures, si activée dans l'admin)
// WhatsApp n'autorise, pour un premier message envoyé par une entreprise, qu'un MODÈLE validé par Meta :
// le modèle (par défaut « panier_abandonne », langue « fr ») doit contenir 4 variables :
//   {{1}} prénom · {{2}} articles · {{3}} montant · {{4}} lien du panier
// Secrets : WHATSAPP_TOKEN, WHATSAPP_PHONE_NUMBER_ID, (WHATSAPP_TEMPLATE, WHATSAPP_TEMPLATE_LANG), CART_CRON_KEY.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const db = createClient(URL_, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const env = (k: string, d = "") => Deno.env.get(k) ?? d;
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info, x-amashia-page", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const configured = () => !!(env("WHATSAPP_TOKEN") && env("WHATSAPP_PHONE_NUMBER_ID"));
const fcfa = (n: number) => `${Math.round(n).toLocaleString("fr-FR").replace(/ /g, " ")} FCFA`;

type Cart = { user_id: string; name: string | null; phone: string | null; value: number; qty: number; reminders: number; last_at: string; items: { title: string }[] };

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
  const vars = [first, articles, fcfa(c.value), "https://amachia.com/cart"];
  let status: "sent" | "failed" = "failed", error: string | null = null;
  if (!to) error = "Numéro de téléphone absent ou invalide";
  else {
    const r = await fetch(`https://graph.facebook.com/v21.0/${env("WHATSAPP_PHONE_NUMBER_ID")}/messages`, {
      method: "POST", headers: { Authorization: `Bearer ${env("WHATSAPP_TOKEN")}`, "Content-Type": "application/json" },
      body: JSON.stringify({ messaging_product: "whatsapp", to, type: "template", template: {
        name: env("WHATSAPP_TEMPLATE", "panier_abandonne"), language: { code: env("WHATSAPP_TEMPLATE_LANG", "fr") },
        components: [{ type: "body", parameters: vars.map((text) => ({ type: "text", text })) }] } }),
    });
    const d = await r.json().catch(() => ({}));
    if (r.ok && !d.error) status = "sent"; else error = String(d.error?.error_user_msg || d.error?.message || `Erreur ${r.status}`).slice(0, 300);
  }
  await db.from("cart_reminders").insert({ user_id: c.user_id, mode, phone: to, message: `Modèle ${env("WHATSAPP_TEMPLATE", "panier_abandonne")} : ${vars.join(" | ")}`, cart_value: c.value, status, error, sent_by: by });
  return { user_id: c.user_id, status, error };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const b = await req.json().catch(() => ({}));

    // relance automatique planifiée
    if (b.action === "cron") {
      if (!env("CART_CRON_KEY") || req.headers.get("x-cron-key") !== env("CART_CRON_KEY")) return json({ error: "Non autorisé" }, 401);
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
