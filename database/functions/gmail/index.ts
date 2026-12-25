// Fonction « gmail » : boîte e-mail de l'entreprise (Gmail / Google Workspace) gérée depuis l'admin.
//  POST {action:"status"}                         → boîte connectée ? (adresse)
//  POST {action:"start", return_to}               → adresse de connexion Google
//  GET  /gmail/callback                           → retour de Google : jetons gardés sur le serveur
//  POST {action:"list", q?, label?, pageToken?}   → messages (expéditeur, objet, extrait, date, non lu)
//  POST {action:"get", id}                        → message complet (texte, HTML, pièces jointes)
//  POST {action:"attachment", id, attachmentId}   → contenu d'une pièce jointe (base64)
//  POST {action:"send", to, cc?, subject, html, threadId?, inReplyTo?, references?}
//  POST {action:"modify", id, add?, remove?}      → lu / non lu, archiver, corbeille, important
//  POST {action:"labels"}                         → dossiers et nombre de non lus
//  POST {action:"markAllRead", label?}            → tous les e-mails non lus du dossier marqués comme lus
//  POST {action:"disconnect"}
// Chaque action est réservée aux administrateurs ayant la section « Messagerie » (vérifié par la base, double authentification comprise).
// Secrets : GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const db = createClient(URL_, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
const env = (k: string) => Deno.env.get(k) ?? "";
const REDIRECT = `${URL_}/functions/v1/gmail/callback`;
const ADMIN = "https://monadmincest.amachia.com/emails";
const G = "https://gmail.googleapis.com/gmail/v1/users/me";
const SCOPES = "openid email https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/gmail.send";
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info, x-amashia-page", "Access-Control-Allow-Methods": "GET, POST, OPTIONS" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const b64url = (s: string) => btoa(unescape(encodeURIComponent(s))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const fromB64url = (s: string) => { try { return decodeURIComponent(escape(atob(s.replace(/-/g, "+").replace(/_/g, "/")))); } catch { try { return atob(s.replace(/-/g, "+").replace(/_/g, "/")); } catch { return ""; } } };

// accès retiré ou expiré côté Google (mot de passe changé, accès révoqué, application Google en mode « Test » : 7 jours)
class Expired extends Error { constructor() { super("L'accès à la boîte Gmail a expiré : cliquez sur « Reconnecter mon compte Gmail »."); } }
async function token(): Promise<{ token: string; email: string } | null> {
  const { data: m } = await db.from("admin_mailboxes").select("*").eq("provider", "gmail").order("updated_at", { ascending: false }).limit(1).maybeSingle();
  if (!m) return null;
  if (m.access_token && m.token_expires_at && new Date(m.token_expires_at).getTime() > Date.now() + 60_000) return { token: m.access_token, email: m.email };
  const r = await fetch("https://oauth2.googleapis.com/token", { method: "POST", body: new URLSearchParams({ client_id: env("GOOGLE_CLIENT_ID"), client_secret: env("GOOGLE_CLIENT_SECRET"), refresh_token: m.refresh_token, grant_type: "refresh_token" }) });
  const d = await r.json();
  if (!d.access_token) {
    if (d.error === "invalid_grant") throw new Expired();
    throw new Error(d.error_description ?? "Connexion Google impossible.");
  }
  await db.from("admin_mailboxes").update({ access_token: d.access_token, token_expires_at: new Date(Date.now() + d.expires_in * 1000).toISOString(), updated_at: new Date().toISOString() }).eq("id", m.id);
  return { token: d.access_token, email: m.email };
}
async function gm(tk: string, path: string, init: RequestInit = {}) {
  const r = await fetch(`${G}${path}`, { ...init, headers: { Authorization: `Bearer ${tk}`, "Content-Type": "application/json", ...(init.headers ?? {}) } });
  const d = r.status === 204 ? {} : await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(d.error?.message ?? `Erreur Gmail ${r.status}`);
  return d;
}
type Part = { mimeType: string; filename?: string; body?: { data?: string; size?: number; attachmentId?: string }; parts?: Part[]; headers?: { name: string; value: string }[] };
const hdr = (h: { name: string; value: string }[] | undefined, n: string) => h?.find((x) => x.name.toLowerCase() === n.toLowerCase())?.value ?? "";
function walk(p: Part, out: { html: string; text: string; files: { name: string; type: string; size: number; attachmentId: string }[] }) {
  if (p.filename && p.body?.attachmentId) out.files.push({ name: p.filename, type: p.mimeType, size: p.body.size ?? 0, attachmentId: p.body.attachmentId });
  else if (p.mimeType === "text/html" && p.body?.data) out.html += fromB64url(p.body.data);
  else if (p.mimeType === "text/plain" && p.body?.data) out.text += fromB64url(p.body.data);
  for (const c of p.parts ?? []) walk(c, out);
}
const encWord = (s: string) => /^[\x20-\x7e]*$/.test(s) ? s : `=?UTF-8?B?${btoa(unescape(encodeURIComponent(s)))}?=`;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const url = new URL(req.url);

  // ── retour de Google ──
  if (url.pathname.endsWith("/gmail/callback")) {
    const back = (q: string) => Response.redirect(`${ADMIN}?${q}`, 302);
    try {
      const state = url.searchParams.get("state") ?? "";
      const { data: st } = await db.from("admin_mail_oauth_states").select("*").eq("state", state).maybeSingle();
      if (!st || Date.now() - new Date(st.created_at).getTime() > 15 * 60_000) return back("mail_error=" + encodeURIComponent("Connexion expirée : réessayez."));
      await db.from("admin_mail_oauth_states").delete().eq("state", state);
      const code = url.searchParams.get("code");
      if (!code) return back("mail_error=" + encodeURIComponent("Connexion annulée."));
      const r = await fetch("https://oauth2.googleapis.com/token", { method: "POST", body: new URLSearchParams({ code, client_id: env("GOOGLE_CLIENT_ID"), client_secret: env("GOOGLE_CLIENT_SECRET"), redirect_uri: REDIRECT, grant_type: "authorization_code" }) });
      const d = await r.json();
      if (!d.access_token) return back("mail_error=" + encodeURIComponent(d.error_description ?? "Google a refusé la connexion."));
      const who = await (await fetch("https://openidconnect.googleapis.com/v1/userinfo", { headers: { Authorization: `Bearer ${d.access_token}` } })).json();
      const { data: old } = await db.from("admin_mailboxes").select("refresh_token").eq("email", who.email).maybeSingle();
      const refresh = d.refresh_token ?? old?.refresh_token;
      if (!refresh) return back("mail_error=" + encodeURIComponent("Google n'a pas donné d'accès permanent : retirez Amachia des applications de votre compte Google puis reconnectez."));
      await db.from("admin_mailboxes").delete().neq("email", who.email); // une seule boîte connectée
      await db.from("admin_mailboxes").upsert({ provider: "gmail", email: who.email, refresh_token: refresh, access_token: d.access_token, token_expires_at: new Date(Date.now() + d.expires_in * 1000).toISOString(), connected_by: st.user_id, updated_at: new Date().toISOString() }, { onConflict: "email" });
      return back("mail_connected=1");
    } catch (e) { return back("mail_error=" + encodeURIComponent(String((e as Error).message).slice(0, 200))); }
  }

  try {
    const auth = req.headers.get("authorization") ?? "";
    const asUser = createClient(URL_, ANON, { global: { headers: { Authorization: auth, "x-amashia-page": "/emails" } }, auth: { persistSession: false } });
    const { data: uid, error: gErr } = await asUser.rpc("admin_mail_guard");
    if (gErr || !uid) return json({ error: gErr?.message ?? "Accès refusé." }, 403);
    const b = await req.json().catch(() => ({}));
    const ok = !!(env("GOOGLE_CLIENT_ID") && env("GOOGLE_CLIENT_SECRET"));

    if (b.action === "status") {
      const { data: m } = await db.from("admin_mailboxes").select("email, updated_at").limit(1).maybeSingle();
      // accès encore valable ? (sinon l'admin propose directement de reconnecter la boîte)
      let expired = false;
      if (m && ok) { try { await token(); } catch (e) { expired = e instanceof Expired; } }
      return json({ configured: ok, email: m?.email ?? null, expired });
    }
    if (b.action === "start") {
      if (!ok) return json({ error: "La connexion Gmail n'est pas encore activée : il manque les codes Google (GOOGLE_CLIENT_ID et GOOGLE_CLIENT_SECRET).", not_configured: true }, 503);
      const state = crypto.randomUUID() + crypto.randomUUID();
      await db.from("admin_mail_oauth_states").insert({ state, user_id: uid });
      const q = new URLSearchParams({ client_id: env("GOOGLE_CLIENT_ID"), redirect_uri: REDIRECT, response_type: "code", scope: SCOPES, access_type: "offline", prompt: "consent", include_granted_scopes: "true", state });
      return json({ auth_url: `https://accounts.google.com/o/oauth2/v2/auth?${q}` });
    }
    if (b.action === "disconnect") {
      const { data: m } = await db.from("admin_mailboxes").select("id, refresh_token").limit(1).maybeSingle();
      if (m) { await fetch(`https://oauth2.googleapis.com/revoke?token=${encodeURIComponent(m.refresh_token)}`, { method: "POST" }).catch(() => {}); await db.from("admin_mailboxes").delete().eq("id", m.id); }
      return json({ ok: true });
    }

    const t = await token();
    if (!t) return json({ error: "Aucune boîte Gmail connectée.", not_connected: true }, 400);

    if (b.action === "labels") {
      const ids = ["INBOX", "SENT", "DRAFT", "SPAM", "TRASH", "STARRED", "IMPORTANT"];
      const res = await Promise.all(ids.map((id) => gm(t.token, `/labels/${id}`).catch(() => null)));
      return json({ email: t.email, labels: res.filter(Boolean).map((l: any) => ({ id: l.id, unread: l.messagesUnread ?? 0, total: l.messagesTotal ?? 0 })) });
    }
    if (b.action === "list") {
      const q = new URLSearchParams({ maxResults: "25" });
      if (b.q) q.set("q", String(b.q).slice(0, 200));
      q.set("labelIds", String(b.label ?? "INBOX"));
      if (b.pageToken) q.set("pageToken", String(b.pageToken));
      const l = await gm(t.token, `/messages?${q}`);
      const msgs = await Promise.all((l.messages ?? []).map((m: { id: string }) => gm(t.token, `/messages/${m.id}?format=metadata&metadataHeaders=From&metadataHeaders=To&metadataHeaders=Subject&metadataHeaders=Date`).catch(() => null)));
      return json({ email: t.email, nextPageToken: l.nextPageToken ?? null, estimate: l.resultSizeEstimate ?? 0, items: msgs.filter(Boolean).map((m: any) => ({
        id: m.id, threadId: m.threadId, snippet: m.snippet, unread: (m.labelIds ?? []).includes("UNREAD"), starred: (m.labelIds ?? []).includes("STARRED"),
        from: hdr(m.payload?.headers, "From"), to: hdr(m.payload?.headers, "To"), subject: hdr(m.payload?.headers, "Subject"), date: Number(m.internalDate) || null,
        attachments: (m.payload?.parts ?? []).some((p: Part) => !!p.filename) })) });
    }
    if (b.action === "get") {
      const m = await gm(t.token, `/messages/${encodeURIComponent(b.id)}?format=full`);
      const out = { html: "", text: "", files: [] as { name: string; type: string; size: number; attachmentId: string }[] };
      walk(m.payload as Part, out);
      const h = m.payload?.headers;
      if ((m.labelIds ?? []).includes("UNREAD")) await gm(t.token, `/messages/${m.id}/modify`, { method: "POST", body: JSON.stringify({ removeLabelIds: ["UNREAD"] }) }).catch(() => {});
      return json({ id: m.id, threadId: m.threadId, from: hdr(h, "From"), to: hdr(h, "To"), cc: hdr(h, "Cc"), subject: hdr(h, "Subject"), date: Number(m.internalDate) || null,
        messageId: hdr(h, "Message-ID") || hdr(h, "Message-Id"), references: hdr(h, "References"), html: out.html, text: out.text, attachments: out.files, labels: m.labelIds ?? [] });
    }
    if (b.action === "attachment") {
      const a = await gm(t.token, `/messages/${encodeURIComponent(b.id)}/attachments/${encodeURIComponent(b.attachmentId)}`);
      return json({ data: String(a.data ?? "").replace(/-/g, "+").replace(/_/g, "/") });
    }
    if (b.action === "send") {
      const to = String(b.to ?? "").trim();
      if (!/@/.test(to)) return json({ error: "Destinataire invalide." }, 400);
      const boundary = "amachia" + crypto.randomUUID().replace(/-/g, "");
      const html = String(b.html ?? "");
      const text = html.replace(/<br\s*\/?>/gi, "\n").replace(/<\/p>/gi, "\n").replace(/<[^>]+>/g, "").replace(/&nbsp;/g, " ");
      const lines = [
        `From: ${t.email}`, `To: ${to}`, ...(b.cc ? [`Cc: ${String(b.cc)}`] : []), `Subject: ${encWord(String(b.subject ?? "(sans objet)"))}`,
        "MIME-Version: 1.0", ...(b.inReplyTo ? [`In-Reply-To: ${b.inReplyTo}`, `References: ${[b.references, b.inReplyTo].filter(Boolean).join(" ")}`] : []),
        `Content-Type: multipart/alternative; boundary="${boundary}"`, "",
        `--${boundary}`, "Content-Type: text/plain; charset=UTF-8", "", text, "",
        `--${boundary}`, "Content-Type: text/html; charset=UTF-8", "", html, "", `--${boundary}--`,
      ];
      const sent = await gm(t.token, "/messages/send", { method: "POST", body: JSON.stringify({ raw: b64url(lines.join("\r\n")), ...(b.threadId ? { threadId: b.threadId } : {}) }) });
      return json({ ok: true, id: sent.id });
    }
    if (b.action === "markAllRead") {
      // par lots de 500 (limite Gmail : 1000 par appel), 20 lots au plus par clic
      const label = String(b.label ?? "INBOX");
      let done = 0;
      for (let i = 0; i < 20; i++) {
        const q = new URLSearchParams({ maxResults: "500", labelIds: "UNREAD" });
        q.append("labelIds", label);
        const l = await gm(t.token, `/messages?${q}`);
        const ids = (l.messages ?? []).map((m: { id: string }) => m.id);
        if (!ids.length) break;
        await gm(t.token, "/messages/batchModify", { method: "POST", body: JSON.stringify({ ids, removeLabelIds: ["UNREAD"] }) });
        done += ids.length;
        if (ids.length < 500) break;
      }
      return json({ ok: true, count: done });
    }
    if (b.action === "modify") {
      if (b.trash) { await gm(t.token, `/messages/${encodeURIComponent(b.id)}/trash`, { method: "POST" }); return json({ ok: true }); }
      await gm(t.token, `/messages/${encodeURIComponent(b.id)}/modify`, { method: "POST", body: JSON.stringify({ addLabelIds: b.add ?? [], removeLabelIds: b.remove ?? [] }) });
      return json({ ok: true });
    }
    return json({ error: "Action inconnue." }, 400);
  } catch (e) {
    if (e instanceof Expired) return json({ error: e.message, expired: true }, 401);
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
