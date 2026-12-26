// Fonction « tomtom » : fonds de carte TomTom pour les applications Amachia, sans jamais montrer la clé.
//  GET  /tomtom/tile/{z}/{x}/{y}   → tuile de carte (PNG), gardée 7 jours en cache par le téléphone
//  GET  /tomtom/route?from=lng,lat&to=lng,lat → itinéraire le plus rapide à moto, trafic en temps réel (instructions en français)
//  GET  /tomtom/config            → fond de carte à utiliser : « tomtom » si choisi dans l'admin ET clé valable, sinon « openfreemap »
//  POST {action:"status"}          → clé enregistrée ? (et testée auprès de TomTom) : réservé aux administrateurs
// Secret : TOMTOM_API_KEY (Supabase → Edge Functions → Secrets), utilisée uniquement ici, côté serveur.
// (TOMTOM_API_KEY_SECRET n'est pas nécessaire aux cartes : elle reste dans les secrets, jamais envoyée aux applications.)
// Seules les applications Amachia (app livreur, sites et admins) peuvent demander des tuiles.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const KEY = () => Deno.env.get("TOMTOM_API_KEY") ?? "";
const ORIGIN_OK = /^(capacitor:\/\/localhost|https?:\/\/localhost(:\d+)?|https:\/\/([a-z0-9-]+\.)?amachia\.com|https:\/\/amash[a-z0-9-]*\.vercel\.app|https:\/\/amach[a-z0-9-]*\.vercel\.app)$/;
const cors = (o: string | null) => ({ "Access-Control-Allow-Origin": o && ORIGIN_OK.test(o) ? o : "https://localhost", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info", "Access-Control-Allow-Methods": "GET, POST, OPTIONS", Vary: "Origin" });
// la clé peut être limitée à des domaines dans TomTom : le serveur se présente comme amachia.com
const TT_HEADERS = { Referer: "https://amachia.com/", Origin: "https://amachia.com" };
const tile = (z: number, x: number, y: number) => `https://api.tomtom.com/map/1/tile/basic/main/${z}/${x}/${y}.png?key=${encodeURIComponent(KEY())}&view=Unified&language=fr-FR`;

// clé testée auprès de TomTom (une tuile de Yaoundé), résultat gardé 10 minutes : jamais de carte vide si la clé manque ou est refusée
let keyCheck: { ok: boolean; at: number; key: string } | null = null;
async function keyWorks(): Promise<boolean> {
  const k = KEY();
  if (!k) return false;
  if (keyCheck && keyCheck.key === k && Date.now() - keyCheck.at < (keyCheck.ok ? 600_000 : 60_000)) return keyCheck.ok; // refus revérifié chaque minute
  const r = await fetch(tile(12, 2178, 2004), { headers: TT_HEADERS }).catch(() => null);
  keyCheck = { ok: !!r?.ok, at: Date.now(), key: k };
  return keyCheck.ok;
}

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  const h = cors(origin);
  if (req.method === "OPTIONS") return new Response(null, { headers: h });
  const url = new URL(req.url);
  const m = url.pathname.match(/\/tomtom\/tile\/(\d{1,2})\/(\d{1,7})\/(\d{1,7})(?:\.png)?$/);

  if (req.method === "GET" && /\/tomtom\/config$/.test(url.pathname)) {
    const json = (b: unknown) => new Response(JSON.stringify(b), { headers: { ...h, "Content-Type": "application/json", "Cache-Control": "public, max-age=300" } });
    const { data } = await createClient(URL_, ANON, { auth: { persistSession: false } }).rpc("map_config");
    const wanted = (data as { provider?: string } | null)?.provider === "tomtom";
    return json({ provider: wanted && await keyWorks() ? "tomtom" : "openfreemap" });
  }

  if (req.method === "GET" && /\/tomtom\/route$/.test(url.pathname)) {
    const ref = origin ?? (() => { try { return new URL(req.headers.get("referer") ?? "").origin; } catch { return null; } })();
    if (!ref || !ORIGIN_OK.test(ref)) return new Response("Accès refusé", { status: 403, headers: h });
    if (!KEY()) return new Response("Clé TomTom absente", { status: 503, headers: h });
    const pt = (v: string | null) => { const [lng, lat] = (v ?? "").split(",").map(Number); return Number.isFinite(lng) && Number.isFinite(lat) && Math.abs(lat) <= 90 && Math.abs(lng) <= 180 ? { lng, lat } : null; };
    const a = pt(url.searchParams.get("from")), b = pt(url.searchParams.get("to"));
    if (!a || !b) return new Response("Points invalides", { status: 400, headers: h });
    const mode = url.searchParams.get("mode") === "car" ? "car" : "motorcycle";
    const q = new URLSearchParams({ key: KEY(), traffic: "true", routeType: "fastest", travelMode: mode, instructionsType: "text", language: "fr-FR", routeRepresentation: "polyline", computeTravelTimeFor: "all" });
    const r = await fetch(`https://api.tomtom.com/routing/1/calculateRoute/${a.lat},${a.lng}:${b.lat},${b.lng}/json?${q}`, { headers: TT_HEADERS }).catch(() => null);
    if (!r?.ok) return new Response(JSON.stringify({ error: "Itinéraire TomTom indisponible", http: r?.status ?? null, reason: r ? ((await r.json().catch(() => null))?.detailedError?.code ?? null) : null }), { status: 502, headers: { ...h, "Content-Type": "application/json" } });
    // deno-lint-ignore no-explicit-any
    const d: any = await r.json();
    const rt = d?.routes?.[0];
    if (!rt) return new Response(JSON.stringify({ error: "Aucun itinéraire" }), { status: 404, headers: { ...h, "Content-Type": "application/json" } });
    // format compact : points [lng, lat], durée avec trafic, instructions (position sur le trajet, manœuvre, rue, texte français)
    const coords = rt.legs.flatMap((l: { points: { latitude: number; longitude: number }[] }) => l.points.map((p) => [Math.round(p.longitude * 1e6) / 1e6, Math.round(p.latitude * 1e6) / 1e6]));
    const steps = (rt.guidance?.instructions ?? []).map((i: { routeOffsetInMeters: number; travelTimeInSeconds: number; point: { latitude: number; longitude: number }; maneuver: string; street?: string; message?: string; roundaboutExitNumber?: number }) => ({
      at: i.routeOffsetInMeters, time: i.travelTimeInSeconds, location: [i.point.longitude, i.point.latitude], maneuver: i.maneuver, street: i.street ?? "", message: i.message ?? "", exit: i.roundaboutExitNumber ?? null }));
    return new Response(JSON.stringify({ coords, distance: rt.summary.lengthInMeters, duration: rt.summary.travelTimeInSeconds, traffic_delay: rt.summary.trafficDelayInSeconds ?? 0, steps }),
      { headers: { ...h, "Content-Type": "application/json", "Cache-Control": "no-store" } });
  }

  if (req.method === "GET" && m) {
    // tuiles : uniquement pour les applications Amachia (le navigateur envoie toujours l'origine ou la page d'appel)
    const ref = origin ?? (() => { try { return new URL(req.headers.get("referer") ?? "").origin; } catch { return null; } })();
    if (!ref || !ORIGIN_OK.test(ref)) return new Response("Accès refusé", { status: 403, headers: h });
    if (!KEY()) return new Response("Clé TomTom absente", { status: 503, headers: h });
    const [z, x, y] = [Number(m[1]), Number(m[2]), Number(m[3])];
    if (z > 22 || x >= 2 ** z || y >= 2 ** z) return new Response("Tuile invalide", { status: 400, headers: h });
    const r = await fetch(tile(z, x, y), { headers: TT_HEADERS });
    if (!r.ok) return new Response("Tuile indisponible", { status: r.status === 403 ? 502 : r.status, headers: h });
    return new Response(r.body, { headers: { ...h, "Content-Type": "image/png", "Cache-Control": "public, max-age=604800, immutable" } });
  }

  if (req.method === "POST") {
    const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...h, "Content-Type": "application/json" } });
    const asUser = createClient(URL_, ANON, { global: { headers: { Authorization: req.headers.get("authorization") ?? "" } }, auth: { persistSession: false } });
    const { error } = await asUser.rpc("admin_map_settings", { _provider: null });
    if (error) return json({ error: "Accès réservé aux administrateurs." }, 403);
    const b = await req.json().catch(() => ({}));
    if (b?.action === "status") {
      if (!KEY()) return json({ configured: false, working: false });
      const r = await fetch(tile(12, 2178, 2004), { headers: TT_HEADERS }).catch(() => null); // Yaoundé
      // raison du refus éventuel (sans jamais renvoyer la clé) : domaine non autorisé, produit non activé…
      const reason = r && !r.ok ? ((await r.json().catch(() => null))?.detailedError?.code ?? null) : null;
      return json({ configured: true, working: !!r?.ok, http: r?.status ?? null, reason });
    }
    return json({ error: "Action inconnue." }, 400);
  }
  return new Response("Introuvable", { status: 404, headers: h });
});
