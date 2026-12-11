// Amachia Prime — vérification signée de la remise d'un colis (prise en charge ou livraison).
// L'application du livreur signe la demande avec la clé secrète enfermée dans son téléphone (Android Keystore).
// Cette fonction serveur vérifie la signature avec la clé publique enregistrée, puis seulement transmet
// la demande à la base (fonction réservée au serveur). Aucune décision n'est prise dans l'application.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const b64 = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));

/** Signature ECDSA au format DER (Android) → format brut r||s (WebCrypto). */
function derToRaw(der: Uint8Array): Uint8Array {
  let i = 0;
  if (der[i++] !== 0x30) throw new Error("bad der");
  if (der[i] & 0x80) i += 1 + (der[i] & 0x7f); else i++;
  const part = () => {
    if (der[i++] !== 0x02) throw new Error("bad der");
    const len = der[i++];
    let v = der.slice(i, i + len); i += len;
    while (v.length > 32 && v[0] === 0) v = v.slice(1);
    const out = new Uint8Array(32); out.set(v, 32 - v.length); return out;
  };
  const r = part(), s = part();
  const raw = new Uint8Array(64); raw.set(r, 0); raw.set(s, 32); return raw;
}

const str = (v: unknown) => (v === null || v === undefined ? "" : String(v));

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ ok: false, message: "Méthode non autorisée." }, 405);
  try {
    const auth = req.headers.get("Authorization") ?? "";
    const url = Deno.env.get("SUPABASE_URL")!;
    const userClient = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } } });
    const { data: u } = await userClient.auth.getUser();
    if (!u?.user) return json({ ok: false, message: "Session expirée : reconnectez-vous." }, 401);

    const body = await req.json();
    const { nonce, method, secret, tracking, signature } = body ?? {};
    const kind = body?.kind === "delivery" ? "delivery" : "pickup";
    const info = (body?.info ?? {}) as Record<string, unknown>;
    if (typeof nonce !== "string" || typeof signature !== "string" || (method !== "qr" && method !== "code") || typeof secret !== "string") {
      return json({ ok: false, message: "Demande invalide." }, 400);
    }

    const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
    const { data: c } = await admin.from("couriers").select("id").eq("user_id", u.user.id).eq("status", "active").limit(1).maybeSingle();
    if (!c) return json({ ok: false, message: "Compte livreur introuvable." }, 403);
    const { data: k } = await admin.from("courier_device_keys").select("public_key").eq("courier_id", c.id).is("revoked_at", null).order("created_at", { ascending: false }).limit(1).maybeSingle();
    if (!k) return json({ ok: false, reason: "no_key", message: "Clé du téléphone non enregistrée : rouvrez l'application." }, 200);

    const message = [nonce, kind, method, secret, str(tracking), str(info.device_id), str(info.lat), str(info.lng), str(info.accuracy), info.mock ? "1" : "0"].join("|");
    let valid = false;
    try {
      const key = await crypto.subtle.importKey("spki", b64(k.public_key), { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
      valid = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, derToRaw(b64(signature)), new TextEncoder().encode(message));
      // version précédente de l'application (prise en charge seulement) : message sans le type
      if (!valid && kind === "pickup") {
        const legacy = [nonce, method, secret, str(tracking), str(info.device_id), str(info.lat), str(info.lng), str(info.accuracy), info.mock ? "1" : "0"].join("|");
        valid = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, derToRaw(b64(signature)), new TextEncoder().encode(legacy));
      }
    } catch { valid = false; }
    if (!valid) {
      // signature fausse : on transmet quand même comme « non signée » pour que la base enregistre et alerte
      const { data, error } = await userClient.rpc(kind === "delivery" ? "net_delivery_verify" : "net_handover_verify", { _method: method, _secret: secret, _tracking: tracking ?? null, _info: info });
      if (error) return json({ ok: false, message: error.message }, 200);
      return json(data);
    }
    const { data, error } = await admin.rpc(kind === "delivery" ? "net_delivery_verify_signed" : "net_handover_verify_signed", { _uid: u.user.id, _nonce: nonce, _method: method, _secret: secret, _tracking: tracking ?? null, _info: info });
    if (error) return json({ ok: false, message: error.message.replace(/^.*?:\s(?=[A-ZÀ-Ü])/, "") }, 200);
    return json(data);
  } catch (e) {
    return json({ ok: false, message: "Vérification impossible : réessayez." }, 500);
  }
});
