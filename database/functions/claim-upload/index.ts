// Fonction Supabase « claim-upload » : lien de dépôt à usage unique pour la facture et les photos d'une réclamation
// (colis perdu ou endommagé), dans le coffre privé « claim-docs ». Personne ne peut y lire ces fichiers, sauf l'équipe
// Amachia Prime (double authentification). La clé de service ne sert qu'ici, côté serveur.
// Accès : l'expéditeur connecté (code de suivi + session) ou le destinataire (lien privé). Le serveur vérifie que la
// réclamation est encore recevable (délais, une seule par colis) et limite le nombre de fichiers.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const EXT: Record<string, string> = { "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "image/heic": "heic", "image/heif": "heif", "application/pdf": "pdf" };

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  if (req.method !== "POST") return json({ error: "Méthode non autorisée" }, 405);
  const b = await req.json().catch(() => ({}));
  const kind = b?.kind === "facture" ? "facture" : b?.kind === "photo" ? "photo" : null;
  const ext = EXT[String(b?.type ?? "")];
  if (!kind || !ext) return json({ error: "Fichier non accepté : photo (JPG, PNG, WEBP) ou PDF." }, 400);
  if (kind === "photo" && ext === "pdf") return json({ error: "Une photo est attendue (JPG, PNG ou WEBP)." }, 400);
  const token = typeof b?.token === "string" ? b.token.slice(0, 60) : "";
  const code = typeof b?.code === "string" ? b.code.slice(0, 20) : "";
  let uid: string | null = null;
  if (!token) {
    const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
    const { data } = await db.auth.getUser(jwt);
    uid = data?.user?.id ?? null;
    if (!uid) return json({ error: "Connectez-vous pour faire une réclamation." }, 401);
  }
  const { data: rid, error } = await db.rpc("claim_upload_target", { _code: code || null, _token: token || null, _uid: uid });
  if (error || !rid) return json({ error: "Réclamation impossible pour ce colis (délai dépassé, déjà faite, ou trop de fichiers)." }, 403);
  const path = `claims/${rid}/${kind}-${crypto.randomUUID()}.${ext}`;
  const { data: up, error: e2 } = await db.storage.from("claim-docs").createSignedUploadUrl(path);
  if (e2 || !up) return json({ error: "Envoi impossible pour le moment : réessayez." }, 500);
  return json({ path, token: up.token });
});
