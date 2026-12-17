// Fonction « courier-login » : connexion d'un livreur dans l'application Prime avec son nom, son identifiant (LIV-…)
// ou son numéro, et son mot de passe. L'adresse e-mail du compte est retrouvée CÔTÉ SERVEUR et n'est jamais renvoyée
// à l'application (audit de sécurité S-07) : seule la session est renvoyée, et seulement si le mot de passe est bon.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const admin = createClient(URL_, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const pub = createClient(URL_, Deno.env.get("SUPABASE_ANON_KEY")!, { auth: { persistSession: false } });
// application Android (Capacitor) et site de l'application
const ALLOWED = ["https://localhost", "capacitor://localhost", "http://localhost", "https://amashia-livreur.vercel.app", "http://localhost:5173", "http://localhost:8097"];
const cors = (o: string | null) => ({
  "Access-Control-Allow-Origin": o && ALLOWED.includes(o) ? o : ALLOWED[0],
  "Access-Control-Allow-Headers": "content-type, authorization, apikey, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  Vary: "Origin",
});
const BAD = "Identifiant ou mot de passe incorrect.";

Deno.serve(async (req) => {
  const h = cors(req.headers.get("origin"));
  const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...h, "Content-Type": "application/json" } });
  if (req.method === "OPTIONS") return new Response(null, { headers: h });
  if (req.method !== "POST") return json({ error: "POST uniquement" }, 405);
  try {
    const { ident, password, expect_user } = await req.json().catch(() => ({}));
    const q = String(ident ?? "").trim();
    if (q.length < 3 || q.length > 80) return json({ error: "Indiquez votre nom, votre identifiant ou votre numéro." }, 400);
    if (typeof password !== "string" || !password || password.length > 200) return json({ error: "Indiquez votre mot de passe." }, 400);
    const { data, error: e1 } = await admin.rpc("courier_login_email", { _ident: q });
    if (e1) return json({ error: "Connexion impossible, réessayez." }, 500);
    const r = (data ?? {}) as { email?: string; error?: string };
    // plusieurs livreurs du même nom, trop d'essais… : message clair ; sinon toujours le même message
    if (!r.email) return json({ error: r.error || BAD }, /Trop de tentatives/.test(r.error ?? "") ? 429 : 400);
    const { data: s, error } = await pub.auth.signInWithPassword({ email: r.email, password });
    if (error || !s.session) {
      if (error && /rate|too many/i.test(error.message)) return json({ error: "Trop de tentatives : patientez quelques minutes." }, 429);
      return json({ error: BAD }, 400);
    }
    // écran de verrouillage : le compte doit être celui déjà connecté sur ce téléphone
    if (typeof expect_user === "string" && expect_user && s.user?.id !== expect_user) {
      await admin.auth.admin.signOut(s.session.access_token, "local").catch(() => undefined);
      return json({ error: "Ce nom, identifiant ou numéro ne correspond pas au compte de ce téléphone." }, 400);
    }
    return json({ access_token: s.session.access_token, refresh_token: s.session.refresh_token });
  } catch {
    return json({ error: "Connexion impossible, réessayez." }, 500);
  }
});
