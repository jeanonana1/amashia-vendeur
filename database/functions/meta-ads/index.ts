// Fonction « meta-ads » : gestionnaire de publicités Facebook dans l'espace vendeur (même jeton que « ads-oauth »).
//  POST {action:"overview", range}                 → compte publicitaire + totaux + courbe jour par jour
//  POST {action:"campaigns", range}                → campagnes avec leurs statistiques
//  POST {action:"adsets", campaign_id, range}      → ensembles de publicités d'une campagne (ciblage, budget, stats)
//  POST {action:"ads", adset_id, range}            → publicités d'un ensemble (visuel, texte, aperçu, stats)
//  POST {action:"daily", id, range}                → courbe jour par jour d'une campagne / d'un ensemble / d'une publicité
//  POST {action:"set_status", id, status}          → ACTIVE ou PAUSED (écrit dans Facebook)
//  POST {action:"set_budget", id, daily_budget}    → budget quotidien en unités de la devise du compte
// Toutes les actions vérifient que l'objet appartient bien au compte publicitaire connecté par le vendeur.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const FB = "https://graph.facebook.com/v21.0";
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const RANGES: Record<string, string> = { today: "today", yesterday: "yesterday", "7d": "last_7d", "30d": "last_30d", "90d": "last_90d", month: "this_month", max: "maximum" };
const ZERO_DEC = new Set(["CLP", "COP", "CRC", "HUF", "ISK", "IDR", "JPY", "KRW", "PYG", "TWD", "VND", "XAF", "XOF"]);
const METRICS = "spend,impressions,reach,frequency,clicks,inline_link_clicks,ctr,cpc,cpm,actions,action_values";

// taux de conversion vers le franc CFA (XAF) : fixe pour l'euro et le XOF, du jour pour les autres devises
const fxCache = new Map<string, { at: number; rate: number }>();
async function toXaf(cur: string): Promise<number> {
  if (cur === "XAF" || cur === "XOF") return 1;
  if (cur === "EUR") return 655.957;
  const c = fxCache.get(cur);
  if (c && Date.now() - c.at < 6 * 3600_000) return c.rate;
  try {
    const d = await (await fetch(`https://open.er-api.com/v6/latest/${cur}`)).json();
    const rate = Number(d?.rates?.XAF);
    if (rate > 0) { fxCache.set(cur, { at: Date.now(), rate }); return rate; }
  } catch { /* taux indisponible */ }
  return cur === "USD" ? 600 : 0;
}

async function graph(method: "GET" | "POST", path: string, token: string, params: Record<string, string> = {}) {
  const q = new URLSearchParams({ ...params, access_token: token });
  const r = method === "GET" ? await fetch(`${FB}${path}${path.includes("?") ? "&" : "?"}${q}`) : await fetch(`${FB}${path}`, { method, body: q });
  const d = await r.json();
  if (d.error) { const e = new Error(d.error.error_user_msg || d.error.message || "Erreur Facebook") as Error & { code?: number }; e.code = d.error.code; throw e; }
  return d;
}

type Act = { action_type: string; value: string };
const first = (arr: Act[] | undefined, types: string[]) => { for (const t of types) { const a = arr?.find((x) => x.action_type === t); if (a) return Number(a.value) || 0; } return 0; };
const T = {
  view: ["omni_view_content", "view_content", "offsite_conversion.fb_pixel_view_content"],
  cart: ["omni_add_to_cart", "add_to_cart", "offsite_conversion.fb_pixel_add_to_cart"],
  checkout: ["omni_initiated_checkout", "initiate_checkout", "offsite_conversion.fb_pixel_initiate_checkout"],
  purchase: ["omni_purchase", "purchase", "offsite_conversion.fb_pixel_purchase"],
  landing: ["landing_page_view"],
  messages: ["onsite_conversion.messaging_conversation_started_7d"],
  engagement: ["post_engagement"],
  video: ["video_view"],
};
// statistiques Facebook → chiffres simples (mêmes clés partout)
function norm(i: Record<string, any> | undefined) {
  const spend = Number(i?.spend ?? 0), value = first(i?.action_values, T.purchase), purchases = first(i?.actions, T.purchase);
  return {
    spend, impressions: Number(i?.impressions ?? 0), reach: Number(i?.reach ?? 0), frequency: Number(i?.frequency ?? 0),
    clicks: Number(i?.clicks ?? 0), link_clicks: Number(i?.inline_link_clicks ?? 0), ctr: Number(i?.ctr ?? 0), cpc: Number(i?.cpc ?? 0), cpm: Number(i?.cpm ?? 0),
    view_content: first(i?.actions, T.view), add_to_cart: first(i?.actions, T.cart), checkout: first(i?.actions, T.checkout),
    purchases, purchase_value: value, landing_views: first(i?.actions, T.landing), messages: first(i?.actions, T.messages),
    engagement: first(i?.actions, T.engagement), video_views: first(i?.actions, T.video),
    roas: spend > 0 ? value / spend : 0, cost_per_purchase: purchases > 0 ? spend / purchases : 0,
  };
}
const ins = (range: string) => `insights.date_preset(${RANGES[range] ?? "last_30d"}){${METRICS}}`;
const budgetOut = (v: string | undefined, cur: string) => v == null ? null : Number(v) / (ZERO_DEC.has(cur) ? 1 : 100);
function targeting(t: Record<string, any> | undefined) {
  if (!t) return null;
  const g = t.genders?.length === 1 ? (t.genders[0] === 1 ? "Hommes" : "Femmes") : "Hommes et femmes";
  const geo = t.geo_locations ?? {};
  const places = [...(geo.cities ?? []).map((c: { name: string }) => c.name), ...(geo.regions ?? []).map((r: { name: string }) => r.name), ...(geo.countries ?? [])];
  const interests = (t.flexible_spec ?? []).flatMap((f: Record<string, { name: string }[]>) => [...(f.interests ?? []), ...(f.behaviors ?? [])].map((x) => x.name));
  return { age: `${t.age_min ?? 18}–${t.age_max ?? 65}${t.age_max >= 65 ? "+" : ""} ans`, genders: g, places: places.slice(0, 8), interests: interests.slice(0, 8), advantage: !!t.targeting_automation?.advantage_audience };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const auth = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
    const { data: u } = await db.auth.getUser(auth);
    if (!u?.user) return json({ error: "Connectez-vous à votre espace vendeur." }, 401);
    const { data: conn } = await db.from("seller_ad_connections").select("access_token, ad_account_id, ad_account_name, pixel_id, pixel_name")
      .eq("owner_id", u.user.id).eq("provider", "facebook").eq("status", "connected").order("updated_at", { ascending: false }).limit(1).maybeSingle();
    if (!conn?.access_token || !conn.ad_account_id) return json({ error: "Connectez d'abord votre compte Facebook Ads.", not_connected: true }, 400);
    const tk = conn.access_token as string, act = String(conn.ad_account_id).startsWith("act_") ? conn.ad_account_id : `act_${conn.ad_account_id}`;
    const actNum = act.replace(/^act_/, "");
    const b = await req.json().catch(() => ({}));
    const range = String(b.range ?? "30d");
    const own = async (id: string) => {
      if (!/^\d+$/.test(String(id))) throw new Error("Identifiant invalide.");
      const o = await graph("GET", `/${id}?fields=account_id`, tk);
      if (String(o.account_id) !== actNum) throw new Error("Cet élément n'appartient pas à votre compte publicitaire.");
    };
    const account = async () => graph("GET", `/${act}?fields=name,currency,account_status,amount_spent,balance,spend_cap,timezone_name,disable_reason`, tk);

    try {
      if (b.action === "overview") {
        const [a, tot, days] = await Promise.all([
          account(),
          graph("GET", `/${act}/insights?date_preset=${RANGES[range] ?? "last_30d"}&fields=${METRICS}`, tk),
          graph("GET", `/${act}/insights?date_preset=${RANGES[range] ?? "last_30d"}&time_increment=1&limit=400&fields=spend,impressions,reach,clicks,actions,action_values`, tk),
        ]);
        const fx = await toXaf(a.currency);
        return json({
          fx_to_xaf: fx,
          account: { id: act, name: a.name, currency: a.currency, status: a.account_status, timezone: a.timezone_name, amount_spent: budgetOut(a.amount_spent, a.currency), balance: budgetOut(a.balance, a.currency) },
          pixel: conn.pixel_id ? { id: conn.pixel_id, name: conn.pixel_name } : null,
          totals: norm(tot.data?.[0]),
          daily: (days.data ?? []).map((d: Record<string, any>) => ({ date: d.date_start, ...norm(d) })),
        });
      }
      if (b.action === "campaigns") {
        const a = await account();
        const r = await graph("GET", `/${act}/campaigns?limit=100&fields=id,name,status,effective_status,objective,daily_budget,lifetime_budget,start_time,stop_time,created_time,${ins(range)}`, tk);
        return json({ currency: a.currency, items: (r.data ?? []).map((c: Record<string, any>) => ({
          id: c.id, name: c.name, status: c.status, effective_status: c.effective_status, objective: c.objective,
          daily_budget: budgetOut(c.daily_budget, a.currency), lifetime_budget: budgetOut(c.lifetime_budget, a.currency),
          start_time: c.start_time ?? null, stop_time: c.stop_time ?? null, created_time: c.created_time, stats: norm(c.insights?.data?.[0]) })) });
      }
      if (b.action === "adsets") {
        await own(b.campaign_id);
        const a = await account();
        const r = await graph("GET", `/${b.campaign_id}/adsets?limit=100&fields=id,name,status,effective_status,daily_budget,lifetime_budget,optimization_goal,billing_event,start_time,end_time,targeting,${ins(range)}`, tk);
        return json({ currency: a.currency, items: (r.data ?? []).map((s: Record<string, any>) => ({
          id: s.id, name: s.name, status: s.status, effective_status: s.effective_status, optimization_goal: s.optimization_goal,
          daily_budget: budgetOut(s.daily_budget, a.currency), lifetime_budget: budgetOut(s.lifetime_budget, a.currency),
          start_time: s.start_time ?? null, end_time: s.end_time ?? null, targeting: targeting(s.targeting), stats: norm(s.insights?.data?.[0]) })) });
      }
      if (b.action === "ads") {
        await own(b.adset_id);
        const a = await account();
        const r = await graph("GET", `/${b.adset_id}/ads?limit=100&fields=id,name,status,effective_status,preview_shareable_link,creative{thumbnail_url,image_url,title,body,call_to_action_type,object_story_spec},${ins(range)}`, tk);
        return json({ currency: a.currency, items: (r.data ?? []).map((ad: Record<string, any>) => {
          const cr = ad.creative ?? {}, ld = cr.object_story_spec?.link_data ?? {}, vd = cr.object_story_spec?.video_data ?? {};
          return { id: ad.id, name: ad.name, status: ad.status, effective_status: ad.effective_status, preview: ad.preview_shareable_link ?? null,
            image: cr.image_url || ld.picture || vd.image_url || cr.thumbnail_url || null, title: cr.title || ld.name || vd.title || null,
            body: cr.body || ld.message || vd.message || null, cta: cr.call_to_action_type || ld.call_to_action?.type || vd.call_to_action?.type || null,
            link: ld.link || vd.call_to_action?.value?.link || null, video: !!cr.object_story_spec?.video_data, stats: norm(ad.insights?.data?.[0]) };
        }) });
      }
      // tout le compte d'un coup (ensembles + publicités) pour le diagnostic de rentabilité
      if (b.action === "diagnose") {
        const a = await account();
        const [sets, ads] = await Promise.all([
          graph("GET", `/${act}/adsets?limit=200&fields=id,name,campaign_id,status,effective_status,daily_budget,optimization_goal,targeting,${ins(range)}`, tk),
          graph("GET", `/${act}/ads?limit=200&fields=id,name,campaign_id,adset_id,status,effective_status,creative{thumbnail_url,image_url},${ins(range)}`, tk),
        ]);
        return json({
          currency: a.currency,
          adsets: (sets.data ?? []).map((x: Record<string, any>) => ({ id: x.id, name: x.name, campaign_id: x.campaign_id, status: x.status, effective_status: x.effective_status,
            daily_budget: budgetOut(x.daily_budget, a.currency), optimization_goal: x.optimization_goal, targeting: targeting(x.targeting), stats: norm(x.insights?.data?.[0]) })),
          ads: (ads.data ?? []).map((x: Record<string, any>) => ({ id: x.id, name: x.name, campaign_id: x.campaign_id, adset_id: x.adset_id, status: x.status, effective_status: x.effective_status,
            image: x.creative?.image_url || x.creative?.thumbnail_url || null, stats: norm(x.insights?.data?.[0]) })),
        });
      }
      if (b.action === "daily") {
        await own(b.id);
        const r = await graph("GET", `/${b.id}/insights?date_preset=${RANGES[range] ?? "last_30d"}&time_increment=1&limit=400&fields=spend,impressions,reach,clicks,actions,action_values`, tk);
        return json({ daily: (r.data ?? []).map((d: Record<string, any>) => ({ date: d.date_start, ...norm(d) })) });
      }
      if (b.action === "set_status") {
        if (!["ACTIVE", "PAUSED"].includes(b.status)) return json({ error: "Statut invalide." }, 400);
        await own(b.id);
        await graph("POST", `/${b.id}`, tk, { status: b.status });
        return json({ ok: true });
      }
      if (b.action === "set_budget") {
        await own(b.id);
        const a = await account();
        const v = Number(b.daily_budget);
        if (!(v > 0)) return json({ error: "Budget invalide." }, 400);
        await graph("POST", `/${b.id}`, tk, { daily_budget: String(Math.round(v * (ZERO_DEC.has(a.currency) ? 1 : 100))) });
        return json({ ok: true });
      }
      return json({ error: "Action inconnue." }, 400);
    } catch (e) {
      const err = e as Error & { code?: number };
      const msg = err.code === 190 ? "Votre connexion Facebook a expiré : cliquez sur « Changer de compte » pour la renouveler." : err.code === 200 || err.code === 10 ? "Facebook refuse cette action : reconnectez votre compte (« Changer de compte ») et acceptez toutes les autorisations." : err.message;
      return json({ error: msg }, 400);
    }
  } catch (e) {
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
