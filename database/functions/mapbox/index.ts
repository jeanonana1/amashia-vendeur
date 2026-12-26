// Fonction « mapbox » : carte et itinéraires Mapbox pour l'application livreur, sans jamais montrer le jeton.
//  GET  /mapbox/config            → fond de carte de l'app livreur : « mapbox » si choisi dans l'admin ET jeton valable, sinon TomTom / OpenFreeMap
//  GET  /mapbox/tile/{z}/{x}/{y}   → tuile du style Mapbox « Streets » (toutes les rues), gardée 7 jours en cache
//  GET  /mapbox/route?from=lng,lat&to=lng,lat → itinéraire le plus rapide avec le trafic (Directions « driving-traffic »), étapes en français
//  POST {action:"status"}          → jeton enregistré ? carte et itinéraires acceptés par Mapbox ? (administrateurs)
// Secret : MAPBOX_ACCESS_TOKEN (Supabase → Edge Functions → Secrets), utilisé uniquement ici, côté serveur.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const TOKEN = () => (Deno.env.get("MAPBOX_ACCESS_TOKEN") ?? "").trim();
const ORIGIN_OK = /^(capacitor:\/\/localhost|https?:\/\/localhost(:\d+)?|https:\/\/([a-z0-9-]+\.)?amachia\.com|https:\/\/amash[a-z0-9-]*\.vercel\.app|https:\/\/amach[a-z0-9-]*\.vercel\.app)$/;
const cors = (o: string | null) => ({ "Access-Control-Allow-Origin": o && ORIGIN_OK.test(o) ? o : "https://localhost", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info", "Access-Control-Allow-Methods": "GET, POST, OPTIONS", Vary: "Origin" });
// le jeton peut être limité à des adresses dans Mapbox : le serveur se présente comme amachia.com
const MB_HEADERS = { Referer: "https://amachia.com/", Origin: "https://amachia.com" };
const tileUrl = (z: number, x: number, y: number) => `https://api.mapbox.com/styles/v1/mapbox/streets-v12/tiles/512/${z}/${x}/${y}?access_token=${encodeURIComponent(TOKEN())}`;
const okRef = (req: Request, origin: string | null) => { const ref = origin ?? (() => { try { return new URL(req.headers.get("referer") ?? "").origin; } catch { return null; } })(); return !!ref && ORIGIN_OK.test(ref); };

// jeton testé auprès de Mapbox (une tuile de Yaoundé) : validité gardée 10 min, refus revérifié chaque minute
let check: { ok: boolean; at: number; t: string } | null = null;
async function tokenWorks(): Promise<boolean> {
  const t = TOKEN();
  if (!t) return false;
  if (check && check.t === t && Date.now() - check.at < (check.ok ? 600_000 : 60_000)) return check.ok;
  const r = await fetch(tileUrl(12, 2178, 2004), { headers: MB_HEADERS }).catch(() => null);
  check = { ok: !!r?.ok, at: Date.now(), t };
  return check.ok;
}

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  const h = cors(origin);
  if (req.method === "OPTIONS") return new Response(null, { headers: h });
  const url = new URL(req.url);
  const json = (b: unknown, status = 200, extra: Record<string, string> = {}) => new Response(JSON.stringify(b), { status, headers: { ...h, "Content-Type": "application/json", ...extra } });

  if (req.method === "GET" && /\/mapbox\/config$/.test(url.pathname)) {
    const { data } = await createClient(URL_, ANON, { auth: { persistSession: false } }).rpc("map_config");
    const cfg = (data ?? {}) as { provider?: string; courier_provider?: string };
    let provider = "openfreemap";
    if (cfg.courier_provider === "mapbox" && await tokenWorks()) provider = "mapbox";
    else if (cfg.courier_provider !== "openfreemap") {
      // secours : TomTom si sa clé est valable (vérifiée par la fonction « tomtom »)
      const t = await fetch(`${URL_}/functions/v1/tomtom/config?v=${Math.floor(Date.now() / 60000)}`).then((r) => r.json()).catch(() => null) as { provider?: string } | null;
      if (t?.provider === "tomtom") provider = "tomtom";
    }
    return json({ provider, routing: provider === "mapbox" ? "mapbox" : "auto" }, 200, { "Cache-Control": "public, max-age=300" });
  }

  const m = url.pathname.match(/\/mapbox\/tile\/(\d{1,2})\/(\d{1,7})\/(\d{1,7})$/);
  if (req.method === "GET" && m) {
    if (!okRef(req, origin)) return new Response("Accès refusé", { status: 403, headers: h });
    if (!TOKEN()) return new Response("Jeton Mapbox absent", { status: 503, headers: h });
    const [z, x, y] = [Number(m[1]), Number(m[2]), Number(m[3])];
    if (z > 22 || x >= 2 ** z || y >= 2 ** z) return new Response("Tuile invalide", { status: 400, headers: h });
    const r = await fetch(tileUrl(z, x, y), { headers: MB_HEADERS });
    if (!r.ok) return new Response("Tuile indisponible", { status: r.status === 401 || r.status === 403 ? 502 : r.status, headers: h });
    return new Response(r.body, { headers: { ...h, "Content-Type": r.headers.get("content-type") ?? "image/jpeg", "Cache-Control": "public, max-age=604800, immutable" } });
  }

  if (req.method === "GET" && /\/mapbox\/route$/.test(url.pathname)) {
    if (!okRef(req, origin)) return new Response("Accès refusé", { status: 403, headers: h });
    if (!TOKEN()) return json({ error: "Jeton Mapbox absent" }, 503);
    const pt = (v: string | null) => { const [lng, lat] = (v ?? "").split(",").map(Number); return Number.isFinite(lng) && Number.isFinite(lat) && Math.abs(lat) <= 90 && Math.abs(lng) <= 180 ? [lng, lat] : null; };
    const a = pt(url.searchParams.get("from")), b = pt(url.searchParams.get("to"));
    if (!a || !b) return json({ error: "Points invalides" }, 400);
    const q = new URLSearchParams({ geometries: "geojson", overview: "full", steps: "true", language: "fr", alternatives: "false", access_token: TOKEN() });
    const r = await fetch(`https://api.mapbox.com/directions/v5/mapbox/driving-traffic/${a[0]},${a[1]};${b[0]},${b[1]}?${q}`, { headers: MB_HEADERS }).catch(() => null);
    if (!r?.ok) return json({ error: "Itinéraire Mapbox indisponible", http: r?.status ?? null, reason: r ? ((await r.json().catch(() => null))?.message ?? null) : null }, 502);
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
      if (!TOKEN()) return json({ configured: false, tiles: false, routing: false });
      const [t, d] = await Promise.all([
        fetch(tileUrl(12, 2178, 2004), { headers: MB_HEADERS }).catch(() => null),
        fetch(`https://api.mapbox.com/directions/v5/mapbox/driving-traffic/11.5021,3.848;11.518,3.87?overview=false&access_token=${encodeURIComponent(TOKEN())}`, { headers: MB_HEADERS }).catch(() => null),
      ]);
      const why = async (r: Response | null) => (r && !r.ok ? ((await r.json().catch(() => null))?.message ?? `HTTP ${r.status}`) : null);
      return json({ configured: true, secret_token: TOKEN().startsWith("sk."), tiles: !!t?.ok, routing: !!d?.ok, tiles_reason: await why(t), routing_reason: await why(d) });
    }
    return json({ error: "Action inconnue." }, 400);
  }
  return new Response("Introuvable", { status: 404, headers: h });
});
