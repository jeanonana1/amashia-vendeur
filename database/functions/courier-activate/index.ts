// Fonction Supabase « courier-activate » : premier accès (ou mot de passe oublié) d'un livreur dans l'application.
// Le livreur saisit son numéro, le code à 6 chiffres donné par Amachia (admin → Livreurs) et son mot de passe.
// Le compte de connexion est créé (ou son mot de passe remplacé) avec la clé de service, jamais exposée à l'application.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
// seules l'application Android (Capacitor) et son site peuvent appeler cette fonction depuis un navigateur (audit S-13)
const ALLOWED = ["https://localhost", "capacitor://localhost", "http://localhost", "https://amashia-livreur.vercel.app", "http://localhost:5173", "http://localhost:8097"];
const corsFor = (o: string | null) => ({
  "Access-Control-Allow-Origin": o && ALLOWED.includes(o) ? o : ALLOWED[0],
  "Access-Control-Allow-Headers": "content-type, authorization, apikey, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  Vary: "Origin",
});
export const courierEmail = (digits: string) => `l${digits}@livreur.amashia.cm`;

Deno.serve(async (req) => {
  const cors = corsFor(req.headers.get("origin"));
  const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  try {
    const { phone, code, password } = await req.json().catch(() => ({}));
    // au moins 8 caractères, avec des lettres et des chiffres (audit de sécurité S-09)
    if (typeof password !== "string" || password.length < 8 || password.length > 72 || !/[A-Za-z]/.test(password) || !/\d/.test(password))
      return json({ error: "Choisissez un mot de passe d'au moins 8 caractères, avec des lettres et des chiffres." }, 400);
    if (!/^\d{6}$/.test(String(code ?? ""))) return json({ error: "Le code d'activation contient 6 chiffres." }, 400);
    const { data: chk, error } = await db.rpc("courier_check_activation", { _phone: String(phone ?? ""), _code: String(code) });
    if (error) return json({ error: "Vérification impossible, réessayez." }, 500);
    if (!chk?.ok) return json({ error: chk?.error ?? "Code incorrect." }, 400);

    const email = courierEmail(chk.digits);
    let userId: string | null = chk.user_id ?? null;
    if (userId) {
      const { error: e } = await db.auth.admin.updateUserById(userId, { password, email, email_confirm: true });
      if (e) return json({ error: "Mise à jour du mot de passe impossible." }, 500);
    } else {
      const { data, error: e } = await db.auth.admin.createUser({ email, password, email_confirm: true, user_metadata: { role: "courier", full_name: chk.full_name } });
      if (e || !data.user) return json({ error: "Création du compte impossible : contactez Amachia." }, 500);
      userId = data.user.id;
    }
    await db.rpc("courier_link_account", { _courier: chk.courier_id, _user: userId });
    return json({ ok: true, email });
  } catch {
    return json({ error: "Activation impossible, réessayez." }, 500);
  }
});
