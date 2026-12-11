// Fonction « prime-phone-login » : connexion au site Amachia Prime avec le numéro de téléphone + mot de passe.
// L'adresse e-mail du compte est retrouvée côté serveur (jamais renvoyée au navigateur) ; seule la session est renvoyée.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const admin = createClient(URL_, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const pub = createClient(URL_, Deno.env.get("SUPABASE_ANON_KEY")!, { auth: { persistSession: false } });
const ALLOWED = ["https://prime.amachia.com", "https://amachia-prime.vercel.app", "http://localhost:5173", "http://localhost:8096"];
const cors = (o: string | null) => ({ "Access-Control-Allow-Origin": o && ALLOWED.includes(o) ? o : ALLOWED[0], "Access-Control-Allow-Headers": "content-type, authorization, apikey, x-client-info", "Access-Control-Allow-Methods": "POST, OPTIONS", Vary: "Origin" });

Deno.serve(async (req) => {
  const h = cors(req.headers.get("origin"));
  const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...h, "Content-Type": "application/json" } });
  if (req.method === "OPTIONS") return new Response(null, { headers: h });
  try {
    const { phone, password } = await req.json().catch(() => ({}));
    const d = String(phone ?? "").replace(/\D/g, "").replace(/^237(?=\d{9}$)/, "");
    if (!/^6\d{8}$/.test(d)) return json({ error: "Numéro invalide : 9 chiffres, commence par 6." }, 400);
    if (typeof password !== "string" || !password) return json({ error: "Indiquez votre mot de passe." }, 400);
    const { data: email } = await admin.rpc("net_phone_login_email", { _phone: d });
    // même message que pour un mauvais mot de passe : on ne révèle pas si le numéro existe
    if (!email) return json({ error: "Numéro ou mot de passe incorrect." }, 400);
    const { data, error } = await pub.auth.signInWithPassword({ email: String(email), password });
    if (error || !data.session) {
      if (error && /rate|too many/i.test(error.message)) return json({ error: "Trop de tentatives : patientez quelques minutes." }, 429);
      if (error && /not confirmed/i.test(error.message)) return json({ error: "Adresse e-mail du compte pas encore confirmée : connectez-vous avec votre e-mail." }, 400);
      return json({ error: "Numéro ou mot de passe incorrect." }, 400);
    }
    return json({ access_token: data.session.access_token, refresh_token: data.session.refresh_token });
  } catch {
    return json({ error: "Connexion impossible, réessayez." }, 500);
  }
});
