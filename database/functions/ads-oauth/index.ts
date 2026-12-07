// Fonction « ads-oauth » : connexion officielle des comptes publicitaires Facebook (Meta) et TikTok.
//  POST {action:"start", provider}            → adresse de connexion officielle (vendeur connecté)
//  GET  /ads-oauth/{provider}/callback         → retour de Facebook / TikTok : jeton échangé et gardé côté serveur,
//                                                comptes publicitaires + pixels récupérés, retour vers l'espace vendeur
//  POST {action:"select", provider, account_id, pixel_id} → compte et pixel choisis par le vendeur
//  POST {action:"campaigns", provider}         → vraies campagnes du compte (lecture seule)
// Secrets Supabase requis : FACEBOOK_APP_ID, FACEBOOK_APP_SECRET, TIKTOK_APP_ID, TIKTOK_APP_SECRET.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const db = createClient(URL_, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
// Retour vers le site d'où le vendeur est parti (adresse officielle par défaut).
const ORIGINS: Record<string, string> = { s: "https://seller.amachia.com", v: "https://amashia-vendeur.vercel.app" };
const sellerUrl = (state: string) => `${ORIGINS[state.split(".")[1] ?? "s"] ?? ORIGINS.s}/dashboard/applications`;
const FB = "https://graph.facebook.com/v21.0";
const TT = "https://business-api.tiktok.com/open_api/v1.3";
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info", "Access-Control-Allow-Methods": "GET, POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const back = (q: string, state = "") => Response.redirect(`${sellerUrl(state)}?${q}`, 302);
const redirectUri = (p: string) => `${URL_}/functions/v1/ads-oauth/${p}/callback`;
const env = (k: string) => Deno.env.get(k) ?? "";

async function fbGet(path: string, token: string) {
  const r = await fetch(`${FB}${path}${path.includes("?") ? "&" : "?"}access_token=${encodeURIComponent(token)}`);
  const d = await r.json();
  if (d.error) throw new Error(d.error.message ?? "Erreur Facebook");
  return d;
}
async function ttGet(path: string, token: string) {
  const r = await fetch(`${TT}${path}`, { headers: { "Access-Token": token } });
  const d = await r.json();
  if (d.code !== 0) throw new Error(d.message ?? "Erreur TikTok");
  return d.data;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  const url = new URL(req.url);
  const m = url.pathname.match(/ads-oauth\/(facebook|tiktok)\/callback/);
  try {
    // ── retour de Facebook / TikTok ──
    if (m) {
      const provider = m[1];
      const state = url.searchParams.get("state") ?? "";
      const { data: row } = await db.from("seller_ad_connections").select("id, status, created_at").eq("state", state).eq("provider", provider).maybeSingle();
      if (!row || row.status !== "pending" || Date.now() - new Date(row.created_at).getTime() > 30 * 60_000) return back(`ads_error=${encodeURIComponent("Connexion expirée : réessayez.")}`, state);
      try {
        let token = "", expires: string | null = null, accounts: unknown[] = [];
        if (provider === "facebook") {
          const code = url.searchParams.get("code");
          if (!code) throw new Error(url.searchParams.get("error_description") ?? "Connexion annulée.");
          const t1 = await (await fetch(`${FB}/oauth/access_token?client_id=${env("FACEBOOK_APP_ID")}&redirect_uri=${encodeURIComponent(redirectUri("facebook"))}&client_secret=${env("FACEBOOK_APP_SECRET")}&code=${encodeURIComponent(code)}`)).json();
          if (!t1.access_token) throw new Error(t1.error?.message ?? "Connexion refusée par Facebook.");
          // jeton longue durée (environ 60 jours)
          const t2 = await (await fetch(`${FB}/oauth/access_token?grant_type=fb_exchange_token&client_id=${env("FACEBOOK_APP_ID")}&client_secret=${env("FACEBOOK_APP_SECRET")}&fb_exchange_token=${t1.access_token}`)).json();
          token = t2.access_token ?? t1.access_token;
          expires = t2.expires_in ? new Date(Date.now() + t2.expires_in * 1000).toISOString() : null;
          const acc = await fbGet("/me/adaccounts?fields=id,account_id,name,currency,account_status&limit=100", token);
          accounts = await Promise.all((acc.data ?? []).map(async (a: { id: string; account_id: string; name: string; currency: string; account_status: number }) => {
            let pixels: { id: string; name: string }[] = [];
            try { pixels = (await fbGet(`/${a.id}/adspixels?fields=id,name&limit=50`, token)).data ?? []; } catch { /* sans pixel */ }
            return { id: a.id, name: a.name || a.account_id, currency: a.currency, active: a.account_status === 1, pixels };
          }));
        } else {
          const code = url.searchParams.get("auth_code") ?? url.searchParams.get("code");
          if (!code) throw new Error("Connexion annulée.");
          const r = await (await fetch(`${TT}/oauth2/access_token/`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ app_id: env("TIKTOK_APP_ID"), secret: env("TIKTOK_APP_SECRET"), auth_code: code }) })).json();
          if (r.code !== 0 || !r.data?.access_token) throw new Error(r.message ?? "Connexion refusée par TikTok.");
          token = r.data.access_token;
          const adv = await ttGet(`/oauth2/advertiser/get/?app_id=${env("TIKTOK_APP_ID")}&secret=${env("TIKTOK_APP_SECRET")}`, token);
          accounts = await Promise.all((adv.list ?? []).map(async (a: { advertiser_id: string; advertiser_name: string }) => {
            let pixels: { id: string; name: string }[] = [];
            try { pixels = ((await ttGet(`/pixel/list/?advertiser_id=${a.advertiser_id}&page_size=50`, token)).pixels ?? []).map((p: { pixel_code: string; pixel_name: string }) => ({ id: p.pixel_code, name: p.pixel_name })); } catch { /* sans pixel */ }
            return { id: a.advertiser_id, name: a.advertiser_name, active: true, pixels };
          }));
        }
        await db.from("seller_ad_connections").update({ status: "authorized", access_token: token, token_expires_at: expires, accounts, updated_at: new Date().toISOString() }).eq("id", row.id);
        return back(`ads_connect=${provider}`, state);
      } catch (e) {
        await db.from("seller_ad_connections").update({ status: "error", error: String((e as Error).message).slice(0, 300), updated_at: new Date().toISOString() }).eq("id", row.id);
        return back(`ads_error=${encodeURIComponent(String((e as Error).message).slice(0, 200))}`, state);
      }
    }

    // ── vérification de la configuration (aucun secret renvoyé) ──
    if (url.searchParams.get("check") === "1") {
      const out: Record<string, unknown> = {};
      if (env("FACEBOOK_APP_ID") && env("FACEBOOK_APP_SECRET")) {
        const t = await (await fetch(`${FB}/oauth/access_token?client_id=${env("FACEBOOK_APP_ID")}&client_secret=${env("FACEBOOK_APP_SECRET")}&grant_type=client_credentials`)).json();
        if (t.access_token) {
          const app = await (await fetch(`${FB}/app?fields=name&access_token=${encodeURIComponent(t.access_token)}`)).json();
          out.facebook = { ok: true, app: app.name ?? null };
        } else out.facebook = { ok: false, error: t.error?.message ?? "codes refusés" };
      } else out.facebook = { ok: false, error: "codes absents" };
      out.tiktok = { configured: !!(env("TIKTOK_APP_ID") && env("TIKTOK_APP_SECRET")) };
      return json(out);
    }

    // ── actions du vendeur connecté ──
    const auth = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
    const { data: u } = await db.auth.getUser(auth);
    if (!u?.user) return json({ error: "Connectez-vous à votre espace vendeur." }, 401);
    const body = await req.json().catch(() => ({}));
    const provider = body.provider === "tiktok" ? "tiktok" : body.provider === "facebook" ? "facebook" : null;
    if (!provider) return json({ error: "Plateforme inconnue." }, 400);

    if (body.action === "start") {
      const appId = env(provider === "facebook" ? "FACEBOOK_APP_ID" : "TIKTOK_APP_ID");
      if (!appId || !env(provider === "facebook" ? "FACEBOOK_APP_SECRET" : "TIKTOK_APP_SECRET")) {
        return json({ error: `La connexion ${provider === "facebook" ? "Facebook" : "TikTok"} n'est pas encore activée par Amachia.`, not_configured: true }, 503);
      }
      const origin = req.headers.get("origin") ?? "";
      const state = `${crypto.randomUUID()}.${origin.includes("vercel.app") ? "v" : "s"}`;
      await db.from("seller_ad_connections").insert({ owner_id: u.user.id, provider, state, status: "pending" });
      const auth_url = provider === "facebook"
        ? `https://www.facebook.com/v21.0/dialog/oauth?client_id=${appId}&redirect_uri=${encodeURIComponent(redirectUri("facebook"))}&state=${state}&scope=ads_read,ads_management,business_management,catalog_management`
        : `https://business-api.tiktok.com/portal/auth?app_id=${appId}&state=${state}&redirect_uri=${encodeURIComponent(redirectUri("tiktok"))}`;
      return json({ auth_url });
    }

    const { data: conn } = await db.from("seller_ad_connections").select("*").eq("owner_id", u.user.id).eq("provider", provider).in("status", ["authorized", "connected"]).order("updated_at", { ascending: false }).limit(1).maybeSingle();
    if (!conn?.access_token) return json({ error: "Compte non connecté." }, 404);

    if (body.action === "select") {
      const acc = (conn.accounts as { id: string; name: string; pixels: { id: string; name: string }[] }[]).find((a) => a.id === String(body.account_id));
      if (!acc) return json({ error: "Compte publicitaire introuvable." }, 400);
      const px = acc.pixels.find((p) => p.id === String(body.pixel_id ?? "")) ?? null;
      await db.from("seller_ad_connections").update({ status: "connected", ad_account_id: acc.id, ad_account_name: acc.name, pixel_id: px?.id ?? null, pixel_name: px?.name ?? null, updated_at: new Date().toISOString() }).eq("id", conn.id);
      return json({ ok: true });
    }

    if (body.action === "campaigns") {
      if (!conn.ad_account_id) return json({ campaigns: [] });
      if (provider === "facebook") {
        const d = await fbGet(`/${conn.ad_account_id}/campaigns?fields=id,name,objective,status,daily_budget,insights.date_preset(last_30d){impressions,clicks,ctr,spend}&limit=50`, conn.access_token);
        return json({ campaigns: (d.data ?? []).map((c: Record<string, any>) => ({ id: c.id, name: c.name, objective: c.objective, status: c.status, budget: c.daily_budget ? Number(c.daily_budget) : null,
          impressions: Number(c.insights?.data?.[0]?.impressions ?? 0), clicks: Number(c.insights?.data?.[0]?.clicks ?? 0), ctr: Number(c.insights?.data?.[0]?.ctr ?? 0), spent: Number(c.insights?.data?.[0]?.spend ?? 0) })) });
      }
      const d = await ttGet(`/campaign/get/?advertiser_id=${conn.ad_account_id}&page_size=50`, conn.access_token);
      return json({ campaigns: (d.list ?? []).map((c: Record<string, any>) => ({ id: c.campaign_id, name: c.campaign_name, objective: c.objective_type, status: c.operation_status, budget: c.budget ?? null, impressions: null, clicks: null, ctr: null, spent: null })) });
    }
    return json({ error: "Action inconnue." }, 400);
  } catch (e) {
    return m ? back(`ads_error=${encodeURIComponent("Connexion impossible.")}`, url.searchParams.get("state") ?? "") : json({ error: String((e as Error).message ?? e) }, 500);
  }
});
