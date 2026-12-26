// Fonction « mapbox » : cartes et itinéraires Mapbox pour l'application livreur et les sites web, sans jamais montrer les clés.
//  Clés (secrets Supabase) : MAPBOX_API_KEY_APP pour l'application livreur, MAPBOX_API_KEY_WEB pour les sites web (paramètre ?for=web).
//  GET  /mapbox/config[?for=web]          → fond de carte : « mapbox » si choisi dans l'admin ET clé valable, sinon TomTom / OpenFreeMap
//  GET  /mapbox/tile/{z}/{x}/{y}[?for=web] → tuile du style Mapbox « Streets » (toutes les rues), gardée 7 jours en cache
//  GET  /mapbox/route?from=lng,lat&to=lng,lat → itinéraire le plus rapide avec le trafic (Directions « driving-traffic »), étapes en français
//  POST {action:"status"}                 → clés enregistrées ? cartes et itinéraires acceptés par Mapbox ? (administrateurs)
// Les clés sont utilisées uniquement ici, côté serveur (MAPBOX_ACCESS_TOKEN reste accepté en secours pour l'application).
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const APP_KEY = () => (Deno.env.get("MAPBOX_API_KEY_APP") ?? Deno.env.get("MAPBOX_ACCESS_TOKEN") ?? "").trim();
const WEB_KEY = () => (Deno.env.get("MAPBOX_API_KEY_WEB") ?? "").trim() || APP_KEY();
const ORIGIN_OK = /^(capacitor:\/\/localhost|https?:\/\/localhost(:\d+)?|https:\/\/([a-z0-9-]+\.)?amachia\.com|https:\/\/amash[a-z0-9-]*\.vercel\.app|https:\/\/amach[a-z0-9-]*\.vercel\.app)$/;
const cors = (o: string | null) => ({ "Access-Control-Allow-Origin": o && ORIGIN_OK.test(o) ? o : "https://localhost", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info", "Access-Control-Allow-Methods": "GET, POST, OPTIONS", Vary: "Origin" });
// les clés peuvent être limitées à des adresses dans Mapbox : le serveur se présente comme amachia.com
const MB_HEADERS = { Referer: "https://amachia.com/", Origin: "https://amachia.com" };
// « hd » : tuile haute définition (@2x) pour les écrans de téléphone, sinon les noms des lieux sont flous
const tileUrl = (key: string, z: number, x: number, y: number, hd = false) => `https://api.mapbox.com/styles/v1/mapbox/streets-v12/tiles/512/${z}/${x}/${y}${hd ? "@2x" : ""}?access_token=${encodeURIComponent(key)}`;
const okRef = (req: Request, origin: string | null) => { const ref = origin ?? (() => { try { return new URL(req.headers.get("referer") ?? "").origin; } catch { return null; } })(); return !!ref && ORIGIN_OK.test(ref); };
const why = async (r: Response | null) => (r && !r.ok ? ((await r.json().catch(() => null))?.message ?? `HTTP ${r.status}`) : null);

// clé testée auprès de Mapbox (une tuile de Yaoundé) : validité gardée 10 min, refus revérifié chaque minute
const checks = new Map<string, { ok: boolean; at: number }>();
async function keyWorks(key: string): Promise<boolean> {
  if (!key) return false;
  const c = checks.get(key);
  if (c && Date.now() - c.at < (c.ok ? 600_000 : 60_000)) return c.ok;
  const r = await fetch(tileUrl(key, 12, 2178, 2004), { headers: MB_HEADERS }).catch(() => null);
  checks.set(key, { ok: !!r?.ok, at: Date.now() });
  return !!r?.ok;
}

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  const h = cors(origin);
  if (req.method === "OPTIONS") return new Response(null, { headers: h });
  const url = new URL(req.url);
  const web = url.searchParams.get("for") === "web";
  const key = web ? WEB_KEY() : APP_KEY();
  const json = (b: unknown, status = 200, extra: Record<string, string> = {}) => new Response(JSON.stringify(b), { status, headers: { ...h, "Content-Type": "application/json", ...extra } });

  if (req.method === "GET" && /\/mapbox\/config$/.test(url.pathname)) {
    const { data } = await createClient(URL_, ANON, { auth: { persistSession: false } }).rpc("map_config");
    const cfg = (data ?? {}) as { provider?: string; courier_provider?: string };
    const wanted = web ? cfg.provider : cfg.courier_provider;
    let provider = "openfreemap";
    if (wanted === "mapbox" && await keyWorks(key)) provider = "mapbox";
    else if (wanted !== "openfreemap") {
      // secours : TomTom si sa clé est valable (vérifiée par la fonction « tomtom »)
      const t = await fetch(`${URL_}/functions/v1/tomtom/config?v=${Math.floor(Date.now() / 60000)}`).then((r) => r.json()).catch(() => null) as { provider?: string } | null;
      if (t?.provider === "tomtom") provider = "tomtom";
    }
    return json({ provider, routing: provider === "mapbox" ? "mapbox" : "auto" }, 200, { "Cache-Control": "public, max-age=300" });
  }

  const m = url.pathname.match(/\/mapbox\/tile\/(\d{1,2})\/(\d{1,7})\/(\d{1,7})(@2x)?$/);
  if (req.method === "GET" && m) {
    if (!okRef(req, origin)) return new Response("Accès refusé", { status: 403, headers: h });
    if (!key) return new Response("Clé Mapbox absente", { status: 503, headers: h });
    const [z, x, y] = [Number(m[1]), Number(m[2]), Number(m[3])];
    if (z > 22 || x >= 2 ** z || y >= 2 ** z) return new Response("Tuile invalide", { status: 400, headers: h });
    const r = await fetch(tileUrl(key, z, x, y, !!m[4]), { headers: MB_HEADERS });
    if (!r.ok) return new Response("Tuile indisponible", { status: r.status === 401 || r.status === 403 ? 502 : r.status, headers: h });
    return new Response(r.body, { headers: { ...h, "Content-Type": r.headers.get("content-type") ?? "image/jpeg", "Cache-Control": "public, max-age=604800, immutable" } });
  }

  if (req.method === "GET" && /\/mapbox\/route$/.test(url.pathname)) {
    if (!okRef(req, origin)) return new Response("Accès refusé", { status: 403, headers: h });
    if (!key) return json({ error: "Clé Mapbox absente" }, 503);
    const pt = (v: string | null) => { const [lng, lat] = (v ?? "").split(",").map(Number); return Number.isFinite(lng) && Number.isFinite(lat) && Math.abs(lat) <= 90 && Math.abs(lng) <= 180 ? [lng, lat] : null; };
    const a = pt(url.searchParams.get("from")), b = pt(url.searchParams.get("to"));
    if (!a || !b) return json({ error: "Points invalides" }, 400);
    const q = new URLSearchParams({ geometries: "geojson", overview: "full", steps: "true", language: "fr", alternatives: "false", access_token: key });
    const r = await fetch(`https://api.mapbox.com/directions/v5/mapbox/driving-traffic/${a[0]},${a[1]};${b[0]},${b[1]}?${q}`, { headers: MB_HEADERS }).catch(() => null);
    if (!r?.ok) return json({ error: "Itinéraire Mapbox indisponible", http: r?.status ?? null, reason: await why(r) }, 502);
    // deno-lint-ignore no-explicit-any
    const d: any = await r.json();
    const rt = d?.routes?.[0];
    if (!rt) return json({ error: "Aucun itinéraire" }, 404);
    // même format que les serveurs OpenStreetMap (OSRM) : l'application le lit tel quel
    return json({ routes: [{ distance: rt.distance, duration: rt.duration, geometry: rt.geometry, legs: [{ steps: (rt.legs?.[0]?.steps ?? []).map((s: { maneuver: { type: string; modifier?: string; exit?: number; location: number[] }; name: string; distance: number; duration: number }) =>
      ({ maneuver: { type: s.maneuver.type, modifier: s.maneuver.modifier, exit: s.maneuver.exit, location: s.maneuver.location }, name: s.name ?? "", distance: s.distance, duration: s.duration })) }] }] }, 200, { "Cache-Control": "no-store" });
  }

  if (req.method === "POST") {
    const asUser = createClient(URL_, ANON, { global: { headers: { Authorization: req.headers.get("authorization") ?? "" } }, auth: { persistSession: false } });
    const { error } = await asUser.rpc("admin_courier_map", { _provider: null });
    if (error) return json({ error: "Accès réservé aux administrateurs." }, 403);
    const b = await req.json().catch(() => ({}));
    if (b?.action === "status") {
      const app = APP_KEY(), webKey = (Deno.env.get("MAPBOX_API_KEY_WEB") ?? "").trim();
      const [t, d, w] = await Promise.all([
        app ? fetch(tileUrl(app, 12, 2178, 2004), { headers: MB_HEADERS }).catch(() => null) : Promise.resolve(null),
        app ? fetch(`https://api.mapbox.com/directions/v5/mapbox/driving-traffic/11.5021,3.848;11.518,3.87?overview=false&access_token=${encodeURIComponent(app)}`, { headers: MB_HEADERS }).catch(() => null) : Promise.resolve(null),
        webKey ? fetch(tileUrl(webKey, 12, 2178, 2004), { headers: MB_HEADERS }).catch(() => null) : Promise.resolve(null),
      ]);
      return json({ configured: !!app, secret_token: app.startsWith("sk."), tiles: !!t?.ok, routing: !!d?.ok, tiles_reason: await why(t), routing_reason: await why(d),
        web_configured: !!webKey, web_tiles: !!w?.ok, web_reason: await why(w) });
    }
    return json({ error: "Action inconnue." }, 400);
  }
  return new Response("Introuvable", { status: 404, headers: h });
});
