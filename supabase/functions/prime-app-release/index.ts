// Fonction Supabase « prime-app-release » : annonce une nouvelle version de l'application livreur Prime.
// Appelée par GitHub Actions juste après la publication de l'APK. Elle ne fait confiance à rien de ce qu'on
// lui envoie : elle lit elle-même le numéro de version publié sur le site de téléchargement, et n'annonce
// chaque version qu'une seule fois. Notification envoyée par Firebase (secret FCM_SERVICE_ACCOUNT).
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const VERSION_URL = "https://amashia-livreur.vercel.app/telecharger/version.json";
// première version de l'application qui sait afficher la notification « mise à jour »
const MIN_BUILD = 54;

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { "Content-Type": "application/json" } });
type SA = { project_id: string; client_email: string; private_key: string };

const b64url = (b: ArrayBuffer | string) => {
  const bytes = typeof b === "string" ? new TextEncoder().encode(b) : new Uint8Array(b);
  let s = ""; bytes.forEach((x) => (s += String.fromCharCode(x)));
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};
async function accessToken(sa: SA) {
  const now = Math.floor(Date.now() / 1000);
  const head = b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claim = b64url(JSON.stringify({ iss: sa.client_email, scope: "https://www.googleapis.com/auth/firebase.messaging", aud: "https://oauth2.googleapis.com/token", iat: now, exp: now + 3600 }));
  const pem = sa.private_key.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  const key = await crypto.subtle.importKey("pkcs8", Uint8Array.from(atob(pem), (c) => c.charCodeAt(0)), { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(`${head}.${claim}`));
  const r = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: `${head}.${claim}.${b64url(sig)}` }),
  });
  const d = await r.json();
  if (!d.access_token) throw new Error("Connexion à Firebase refusée");
  return d.access_token as string;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "POST uniquement" }, 405);
  try {
    const v = await fetch(`${VERSION_URL}?t=${Date.now()}`, { headers: { "Cache-Control": "no-cache" } }).then((r) => (r.ok ? r.json() : null));
    const build = Number(v?.build);
    if (!Number.isInteger(build) || build < 1) return json({ error: "version.json illisible" }, 502);
    // une seule annonce par version
    const { error: dup } = await db.from("prime_app_releases").insert({ build, published_at: v.date ?? null, notes: v.notes ?? null });
    if (dup) return json({ ok: true, build, already: true });

    let raw: SA | null = null;
    try { raw = JSON.parse(Deno.env.get("FCM_SERVICE_ACCOUNT") ?? "null"); } catch { raw = null; }
    if (!raw?.private_key) return json({ ok: true, build, sent: 0, note: "FCM non configuré" });
    const { data: toks } = await db.rpc("prime_release_targets", { _build: build, _min: MIN_BUILD });
    const list = (toks ?? []) as string[];
    const token = list.length ? await accessToken(raw) : "";
    const note = Array.isArray(v.notes) && v.notes[0] ? String(v.notes[0]).slice(0, 120) : "";
    let sent = 0;
    for (const t of list) {
      const r = await fetch(`https://fcm.googleapis.com/v1/projects/${raw.project_id}/messages:send`, {
        method: "POST", headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
        body: JSON.stringify({ message: { token: t, data: { kind: "app_update", build: String(build), title: `Nouvelle version de Prime (1.${build})`, body: note ? `${note}\nTouchez pour mettre à jour.` : "Touchez pour mettre à jour l'application." }, android: { priority: "HIGH", ttl: "86400s" } } }),
      });
      if (r.ok) sent++;
    }
    await db.from("prime_app_releases").update({ sent }).eq("build", build);
    return json({ ok: true, build, targets: list.length, sent });
  } catch (e) {
    return json({ error: String((e as Error).message).slice(0, 200) }, 500);
  }
});
