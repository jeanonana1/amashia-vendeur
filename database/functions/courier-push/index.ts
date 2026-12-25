// Fonction Supabase « courier-push » : alertes Firebase (FCM) de l'application livreur Prime.
// Appelée par la base à chaque événement livreur (nouvelle commande, refus, prise, annulation).
// Les vagues de proximité sont respectées : le livreur le plus proche d'abord, puis la zone, puis la ville (délai réglé dans l'admin).
// Courses Amachia Prime : alerte au livreur à qui la course est proposée, retirée si elle passe à un autre.
// Clé d'envoi : secret FCM_SERVICE_ACCOUNT (compte de service Firebase, au format JSON).
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
// navigateur : seule l'application Prime (Capacitor) et son site peuvent appeler cette fonction (audit S-13)
const ALLOWED = ["https://localhost", "capacitor://localhost", "http://localhost", "https://amashia-livreur.vercel.app"];
const corsH = (o: string | null) => ({ "Access-Control-Allow-Origin": o && ALLOWED.includes(o) ? o : ALLOWED[0], "Access-Control-Allow-Headers": "authorization, content-type, apikey", Vary: "Origin" });
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { "Content-Type": "application/json" } });
type SA = { project_id: string; client_email: string; private_key: string };

let cached: { token: string; exp: number } | null = null;
const b64url = (b: ArrayBuffer | Uint8Array | string) => {
  const bytes = typeof b === "string" ? new TextEncoder().encode(b) : new Uint8Array(b instanceof ArrayBuffer ? b : b.buffer);
  let s = ""; bytes.forEach((x) => (s += String.fromCharCode(x)));
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};
function account(): SA | null {
  try { const raw = Deno.env.get("FCM_SERVICE_ACCOUNT"); return raw ? JSON.parse(raw) as SA : null; } catch { return null; }
}
async function accessToken(sa: SA) {
  if (cached && cached.exp > Date.now() + 60_000) return cached.token;
  const now = Math.floor(Date.now() / 1000);
  const head = b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claim = b64url(JSON.stringify({ iss: sa.client_email, scope: "https://www.googleapis.com/auth/firebase.messaging", aud: "https://oauth2.googleapis.com/token", iat: now, exp: now + 3600 }));
  const pem = sa.private_key.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  const der = Uint8Array.from(atob(pem), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(`${head}.${claim}`));
  const r = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: `${head}.${claim}.${b64url(sig)}` }),
  });
  const d = await r.json();
  if (!d.access_token) throw new Error("Connexion à Firebase refusée : " + JSON.stringify(d).slice(0, 200));
  cached = { token: d.access_token, exp: Date.now() + (d.expires_in ?? 3600) * 1000 };
  return cached.token;
}
// vibration de l'alerte (8 s) : 11 vibrations de 0,5 s séparées de 0,25 s, comme dans l'application
const VIBRATE = ["0s", ...Array.from({ length: 21 }, (_, i) => (i % 2 === 0 ? "0.5s" : "0.25s"))];

async function send(sa: SA, token: string, data: Record<string, string>) {
  // nouvelle commande : notification affichée par Android lui-même (téléphone verrouillé, application fermée, même sur
  // les téléphones qui bloquent les messages invisibles), canal « Commandes Prime » avec la sonnerie Prime de 8 s.
  // Application ouverte : Prime reçoit le message et affiche sa propre barre « Nouvelle commande ».
  const alert = data.kind === "new_order" || data.kind === "device_alert";
  const android: Record<string, unknown> = { priority: "HIGH", ttl: "180s" };
  if (alert) android.notification = { channel_id: "prime-commandes-v3", sound: "prime_chime", tag: data.order_id, notification_priority: "PRIORITY_MAX", visibility: "PUBLIC", default_sound: false, default_vibrate_timings: false, vibrate_timings: VIBRATE };
  const message: Record<string, unknown> = { token, data, android };
  if (alert) message.notification = { title: data.title || "📦 Nouvelle course près de vous", body: data.body || "Touchez pour accepter ou refuser." };
  const r = await fetch(`https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
    method: "POST",
    headers: { Authorization: `Bearer ${await accessToken(sa)}`, "Content-Type": "application/json" },
    body: JSON.stringify({ message }),
  });
  if (r.ok) return true;
  const t = await r.text();
  // format de notification refusé : nouvel essai en message simple (l'application joue elle-même la sonnerie)
  if (alert && r.status === 400 && !/registration token|UNREGISTERED/i.test(t)) {
    console.log("FCM notification refusée, envoi simple", t.slice(0, 200));
    const r2 = await fetch(`https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
      method: "POST",
      headers: { Authorization: `Bearer ${await accessToken(sa)}`, "Content-Type": "application/json" },
      body: JSON.stringify({ message: { token, data, android: { priority: "HIGH", ttl: "180s" } } }),
    });
    if (r2.ok) return true;
  }
  // jeton retiré seulement quand Google confirme qu'il n'est plus valable
  if (r.status === 404 || /UNREGISTERED|registration token is not a valid/i.test(t)) await db.rpc("courier_push_drop", { _token: token });
  console.log("FCM", r.status, t.slice(0, 200));
  return false;
}
async function wave(sa: SA, orderId: string) {
  const { data } = await db.rpc("courier_push_targets", { _order: orderId });
  let sent = 0;
  for (const t of (data ?? []) as { tokens: string[]; title: string; body: string; order_number: string }[]) {
    for (const tok of t.tokens) if (await send(sa, tok, { kind: "new_order", order_id: orderId, title: t.title, body: t.body, order_number: t.order_number ?? "" })) sent++;
  }
  return sent;
}
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

// appels internes (base de données, tâches planifiées) : clé gardée dans le coffre-fort Supabase (audit S-13)
async function internalCall(req: Request): Promise<boolean> {
  const k = req.headers.get("x-internal-key") ?? "";
  if (k.length !== 64) return false;
  const { data } = await db.rpc("edge_internal_key_ok", { _k: k });
  return data === true;
}

Deno.serve(async (req) => {
  const h = corsH(req.headers.get("origin"));
  if (req.method === "OPTIONS") return new Response(null, { headers: h });
  const res = await handle(req);
  for (const [k, v] of Object.entries(h)) res.headers.set(k, v);
  return res;
});

async function handle(req: Request): Promise<Response> {
  const sa = account();
  const body = await req.json().catch(() => ({}));
  // l'application demande si les alertes Firebase sont prêtes (sinon elle garde son service d'arrière-plan)
  if (body?.status) return json({ ready: !!sa?.private_key && !!sa?.project_id });
  if (!sa) return json({ error: "Secret FCM_SERVICE_ACCOUNT absent ou illisible" }, 503);
  // vérification de la clé : connexion à Google + envoi « à blanc » (aucune notification réelle)
  if (body?.selftest) {
    if (!(await internalCall(req))) return json({ error: "Accès refusé" }, 403);
    try {
      const tok = await accessToken(sa);
      const r = await fetch(`https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
        method: "POST", headers: { Authorization: `Bearer ${tok}`, "Content-Type": "application/json" },
        body: JSON.stringify({ validate_only: true, message: { topic: "prime-selftest", data: { kind: "selftest" } } }),
      });
      // validité des jetons enregistrés (envoi « à blanc », aucune notification affichée)
      const { data: toks } = await db.from("courier_push_tokens").select("token, updated_at");
      const tokens = [];
      for (const t of (toks ?? []) as { token: string; updated_at: string }[]) {
        const v = await fetch(`https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
          method: "POST", headers: { Authorization: `Bearer ${tok}`, "Content-Type": "application/json" },
          body: JSON.stringify({ validate_only: true, message: { token: t.token, data: { kind: "selftest" }, android: { priority: "HIGH" } } }),
        });
        tokens.push({ updated_at: t.updated_at, status: v.status, detail: v.ok ? "ok" : (await v.text()).slice(0, 160) });
      }
      // format de l'alerte « nouvelle commande » (notification Android + sonnerie Prime) validé à blanc par Google
      let alert_format: unknown = null;
      if (toks?.length) {
        const v = await fetch(`https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
          method: "POST", headers: { Authorization: `Bearer ${tok}`, "Content-Type": "application/json" },
          body: JSON.stringify({ validate_only: true, message: { token: (toks[0] as { token: string }).token, data: { kind: "new_order", order_id: "test" },
            notification: { title: "Test", body: "Test" },
            android: { priority: "HIGH", ttl: "180s", notification: { channel_id: "prime-commandes-v3", sound: "prime_chime", tag: "test", notification_priority: "PRIORITY_MAX", visibility: "PUBLIC", default_sound: false, default_vibrate_timings: false, vibrate_timings: VIBRATE } } } }),
        });
        alert_format = { status: v.status, detail: v.ok ? "ok" : (await v.text()).slice(0, 300) };
      }
      return json({ google_auth: true, project: sa.project_id, fcm_status: r.status, fcm: (await r.text()).slice(0, 200), tokens, alert_format });
    } catch (e) { return json({ google_auth: false, error: String((e as Error).message).slice(0, 300) }); }
  }

  // essai depuis l'application (livreur connecté) : alerte sur ses propres téléphones dans 8 secondes
  if (body?.test) {
    const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
    const { data: u } = await db.auth.getUser(jwt);
    if (!u?.user) return json({ error: "Connectez-vous." }, 401);
    const { data: toks } = await db.rpc("courier_push_mine", { _user: u.user.id });
    const list = (toks ?? []) as string[];
    if (!list.length) return json({ error: "Ce téléphone n'est pas encore enregistré pour les alertes : ouvrez Prime en ligne puis réessayez." }, 404);
    const job = (async () => { await sleep(8000); for (const t of list) await send(sa, t, { kind: "new_order", order_id: crypto.randomUUID(), title: "🔔 Test — alerte Prime", body: "Les alertes fonctionnent : son et vibration même application fermée." }); })();
    // @ts-ignore EdgeRuntime existe sur Supabase
    globalThis.EdgeRuntime?.waitUntil ? EdgeRuntime.waitUntil(job) : await job;
    return json({ ok: true, devices: list.length });
  }

  // alertes de commande : uniquement depuis la base de données
  if (!(await internalCall(req))) return json({ error: "Accès refusé" }, 403);
  // connexion du compte sur un autre téléphone : alerte « C'est moi / Ce n'est pas moi » sur le téléphone du livreur
  if (body?.kind === "device_alert") {
    const reqId = String(body?.request_id ?? "");
    if (!/^[0-9a-f-]{36}$/.test(reqId)) return json({ error: "request_id manquant" }, 400);
    const { data } = await db.rpc("courier_push_device", { _req: reqId });
    const t = data as { tokens: string[]; title: string; body: string } | null;
    let sent = 0;
    for (const tok of t?.tokens ?? []) if (await send(sa, tok, { kind: "device_alert", order_id: reqId, title: t!.title, body: t!.body })) sent++;
    return json({ ok: true, sent });
  }
  // course Amachia Prime proposée à un livreur : alerte sur ses téléphones (son et vibreur, écran verrouillé compris)
  if (body?.kind === "prime_offer" || body?.kind === "prime_taken") {
    const reqId = String(body?.request_id ?? "");
    if (!/^[0-9a-f-]{36}$/.test(reqId)) return json({ error: "request_id manquant" }, 400);
    if (body.kind === "prime_offer") {
      const { data } = await db.rpc("courier_push_prime", { _req: reqId });
      const t = data as { tokens: string[]; title: string; body: string } | null;
      let sent = 0;
      for (const tok of t?.tokens ?? []) if (await send(sa, tok, { kind: "new_order", order_id: reqId, title: t!.title, body: t!.body })) sent++;
      return json({ ok: true, sent });
    }
    const courier = String(body?.courier_id ?? "");
    if (!/^[0-9a-f-]{36}$/.test(courier)) return json({ error: "courier_id manquant" }, 400);
    const { data } = await db.rpc("courier_push_tokens_of", { _courier: courier });
    for (const tok of (data ?? []) as string[]) await send(sa, tok, { kind: "taken", order_id: reqId });
    return json({ ok: true });
  }
  const orderId = String(body?.order_id ?? "");
  if (!/^[0-9a-f-]{36}$/.test(orderId)) return json({ error: "order_id manquant" }, 400);
  if (body.kind === "taken" || body.kind === "cancelled") {
    const { data } = await db.rpc("courier_push_notified", { _order: orderId });
    for (const tok of (data ?? []) as string[]) await send(sa, tok, { kind: String(body.kind), order_id: orderId });
    return json({ ok: true });
  }
  // nouvelle commande : vague immédiate, puis zone 6 km et toute la ville
  const job = (async () => {
    await wave(sa, orderId);
    const { data: o } = await db.from("courier_feed").select("created_at").eq("order_id", orderId).eq("kind", "new_order").order("created_at").limit(1).maybeSingle();
    const t0 = o ? new Date(o.created_at).getTime() : Date.now();
    // vagues calées sur le délai d'acceptation réglé dans l'admin Prime (zone 6 km, puis toute la ville)
    const { data: acc } = await db.rpc("courier_accept_seconds");
    const A = Math.max(10, Number(acc) || 45);
    for (const at of [(A + 1) * 1000, (Math.max(60, 2 * A) + 1) * 1000]) {
      const wait = t0 + at - Date.now();
      if (wait > 0) await sleep(wait);
      const { data: open } = await db.rpc("courier_push_open", { _order: orderId });
      if (!open) break;
      await wave(sa, orderId);
    }
  })();
  // @ts-ignore EdgeRuntime existe sur Supabase
  if (globalThis.EdgeRuntime?.waitUntil) { EdgeRuntime.waitUntil(job); return json({ ok: true, queued: true }); }
  await job; return json({ ok: true });
}
