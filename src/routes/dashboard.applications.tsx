import { createFileRoute, Link } from "@tanstack/react-router";
import { askConfirm } from "@/lib/dialog";
import { useEffect, useState } from "react";
import { DashboardLayout } from "@/components/seller/dashboard/DashboardLayout";
import { Check, Target, MousePointerClick } from "lucide-react";
import { IconFermer as X, IconPlus as Plus, IconStatistiques as BarChart3, IconVoir as Eye } from "@/components/icons/AmachiaIcons";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";

export const Route = createFileRoute("/dashboard/applications")({
  head: () => ({ meta: [{ title: "Applications — Amachia Seller" }, { name: "description", content: "Applications : votre espace vendeur Amachia pour gérer votre activité." }, { property: "og:title", content: "Applications — Amachia Seller" }, { property: "og:description", content: "Applications : votre espace vendeur Amachia pour gérer votre activité." }, { property: "og:type", content: "website" }, { name: "twitter:card", content: "summary" }] }),
  component: AppsPage,
});

type Provider = "facebook" | "tiktok";
type Account = { id: string; name: string; currency?: string; active?: boolean; pixels: { id: string; name: string }[] };
type Conn = { status: "authorized" | "connected"; ad_account_id: string | null; ad_account_name: string | null; pixel_id: string | null; pixel_name: string | null; accounts?: Account[] | null };
type Campaign = { id: string; name: string; objective: string | null; status: string; budget: number | null; impressions: number | null; clicks: number | null; ctr: number | null; spent: number | null };

const APPS = [
  { id: "facebook" as const, name: "Facebook Ads", color: "bg-[#1877F2]", desc: "Publicités Facebook & Instagram, suivi des ventes avec votre pixel.", manager: (acc: string) => `https://adsmanager.facebook.com/adsmanager/manage/campaigns?act=${acc.replace(/^act_/, "")}` },
  // TikTok Ads retiré pour le moment : TikTok n'ouvre pas la publicité aux entreprises du Cameroun.
];
const label = (p: Provider) => (p === "facebook" ? "Facebook" : "TikTok");

/**
 * Connexion des comptes publicitaires en 3 clics : « Connecter » → connexion officielle Facebook / TikTok →
 * choix du compte publicitaire dans une liste (le pixel est rempli automatiquement). Aucun identifiant à chercher.
 */
function AppsPage() {
  const [conns, setConns] = useState<Partial<Record<Provider, Conn>>>({});
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState<Provider | null>(null);
  const [picking, setPicking] = useState<Provider | null>(null);
  const [campaigns, setCampaigns] = useState<Partial<Record<Provider, Campaign[] | "error">>>({});

  async function load() {
    const { data } = await (supabase as any).rpc("seller_ad_connections");
    const c = (data ?? {}) as Partial<Record<Provider, Conn>>;
    setConns(c); setLoading(false);
    return c;
  }
  async function loadCampaigns(p: Provider) {
    const { data, error } = await supabase.functions.invoke("ads-oauth", { body: { action: "campaigns", provider: p } });
    setCampaigns((x) => ({ ...x, [p]: error || (data as { error?: string })?.error ? "error" : ((data as { campaigns: Campaign[] }).campaigns ?? []) }));
  }

  useEffect(() => {
    void (async () => {
      const c = await load();
      const q = new URLSearchParams(window.location.search);
      const back = q.get("ads_connect") as Provider | null;
      const err = q.get("ads_error");
      if (err) toast.error(err);
      if (back && c[back]?.status === "authorized") setPicking(back);
      if (back || err) window.history.replaceState(null, "", window.location.pathname);
      (["facebook"] as Provider[]).forEach((p) => { if (c[p]?.status === "connected") void loadCampaigns(p); });
    })();
  }, []);

  async function connect(p: Provider) {
    setBusy(p);
    const { data, error } = await supabase.functions.invoke("ads-oauth", { body: { action: "start", provider: p } });
    const d = data as { auth_url?: string; error?: string } | null;
    if (d?.auth_url) { window.location.href = d.auth_url; return; }
    setBusy(null);
    let msg = d?.error;
    if (!msg && error) { try { msg = (await (error as { context?: Response }).context?.json())?.error; } catch { /* ignore */ } }
    toast.error(msg ?? "Connexion impossible pour le moment.");
  }
  async function disconnect(p: Provider) {
    if (!(await askConfirm({ title: `Déconnecter ${label(p)} Ads ?`, message: "Amachia n'aura plus accès à ce compte publicitaire.", danger: true }))) return;
    await (supabase as any).rpc("seller_ad_disconnect", { _provider: p });
    setCampaigns((x) => ({ ...x, [p]: undefined }));
    toast.success("Compte déconnecté");
    void load();
  }

  return (
    <DashboardLayout title="Applications" subtitle="Connectez vos comptes publicitaires et votre catalogue en quelques clics">
      <div className="grid md:grid-cols-2 gap-5 mb-8">
        {APPS.map((a) => {
          const c = conns[a.id];
          const connected = c?.status === "connected";
          return (
            <div key={a.id} className="bg-card border border-border rounded-2xl p-6">
              <div className="flex items-start gap-4 mb-4">
                <div className={`w-14 h-14 rounded-2xl ${a.color} grid place-items-center text-white font-extrabold text-lg`}>{a.id === "facebook" ? "f" : "♪"}</div>
                <div className="flex-1">
                  <div className="flex items-center gap-2">
                    <h3 className="font-bold text-lg">{a.name}</h3>
                    {connected && <span className="px-2 py-0.5 rounded-full bg-emerald-500/20 text-emerald-400 text-xs font-semibold flex items-center gap-1"><Check size={10} /> Connecté</span>}
                  </div>
                  <p className="text-sm text-muted-foreground mt-1">{a.desc}</p>
                </div>
              </div>
              {loading ? <div className="h-11 animate-pulse rounded-full bg-secondary" /> : connected ? (
                <div className="space-y-2">
                  <div className="text-xs text-muted-foreground bg-secondary rounded-xl p-3 space-y-0.5">
                    <p>Compte publicitaire : <span className="font-semibold text-foreground">{c.ad_account_name}</span></p>
                    <p>Pixel : <span className="font-semibold text-foreground">{c.pixel_name ?? "aucun"}</span></p>
                  </div>
                  <div className="flex flex-wrap gap-2">
                    <a href={a.manager(c.ad_account_id ?? "")} target="_blank" rel="noreferrer" className="flex-1 py-2.5 rounded-full bg-gradient-primary text-black text-sm font-semibold flex items-center justify-center gap-2"><Plus size={14} /> Nouvelle campagne</a>
                    <button onClick={() => void connect(a.id)} className="px-4 py-2.5 rounded-full bg-secondary text-sm font-semibold">Changer de compte</button>
                    <button onClick={() => void disconnect(a.id)} className="px-4 py-2.5 rounded-full bg-secondary text-sm font-semibold">Déconnecter</button>
                  </div>
                </div>
              ) : c?.status === "authorized" ? (
                <button onClick={() => setPicking(a.id)} className="w-full py-3 rounded-full bg-gradient-primary text-black font-semibold text-sm">Choisir mon compte publicitaire</button>
              ) : (
                <>
                  <button disabled={busy === a.id} onClick={() => void connect(a.id)} className="w-full py-3 rounded-full bg-gradient-primary text-black font-semibold text-sm disabled:opacity-60">{busy === a.id ? "Ouverture…" : `Connecter mon compte ${a.name}`}</button>
                  <p className="mt-2 text-center text-[11px] text-muted-foreground">Connectez-vous à {label(a.id)}, puis choisissez votre compte publicitaire dans la liste. Le pixel est rempli automatiquement.</p>
                </>
              )}
            </div>
          );
        })}
        <CatalogCard fbConnected={conns.facebook?.status === "connected"} loadingFb={loading} />
        <ConversionsCard fbConnected={conns.facebook?.status === "connected"} hasPixel={!!conns.facebook?.pixel_id} loadingFb={loading} />
      </div>

      <div className="bg-card border border-border rounded-2xl p-6">
        <div className="flex items-center justify-between mb-5">
          <h3 className="font-bold flex items-center gap-2"><Target size={18} /> Campagnes publicitaires</h3>
          {conns.facebook?.status === "connected"
            ? <Link to="/dashboard/publicites" className="px-4 py-2 rounded-full bg-gradient-primary text-black text-xs font-semibold">Gestionnaire complet →</Link>
            : <span className="text-xs text-muted-foreground">30 derniers jours · données réelles de vos comptes</span>}
        </div>
        {(["facebook"] as Provider[]).every((p) => conns[p]?.status !== "connected") ? (
          <div className="py-12 text-center text-muted-foreground text-sm">Connectez un compte publicitaire pour voir vos campagnes ici.</div>
        ) : (
          <div className="space-y-3">
            {(["facebook"] as Provider[]).filter((p) => conns[p]?.status === "connected").map((p) => {
              const list = campaigns[p];
              if (list === undefined) return <div key={p} className="h-16 animate-pulse rounded-xl bg-secondary" />;
              if (list === "error") return <p key={p} className="text-sm text-muted-foreground">{label(p)} : campagnes indisponibles pour le moment.</p>;
              if (!list.length) return <p key={p} className="text-sm text-muted-foreground">{label(p)} : aucune campagne sur ce compte. Créez-en une avec « Nouvelle campagne ».</p>;
              return list.map((c) => (
                <div key={c.id} className="border border-border rounded-xl p-4 flex flex-wrap items-center gap-4">
                  <div className={`w-10 h-10 rounded-xl grid place-items-center text-white font-bold ${p === "facebook" ? "bg-[#1877F2]" : "bg-black"}`}>{p === "facebook" ? "f" : "♪"}</div>
                  <div className="flex-1 min-w-[180px]">
                    <p className="font-bold">{c.name}</p>
                    <p className="text-xs text-muted-foreground">{[c.objective, c.status].filter(Boolean).join(" • ")}</p>
                  </div>
                  {c.impressions != null && (
                    <div className="flex gap-5 text-xs">
                      <div><p className="text-muted-foreground flex items-center gap-1"><Eye size={11} /> Vues</p><p className="font-bold text-sm">{c.impressions.toLocaleString("fr-FR")}</p></div>
                      <div><p className="text-muted-foreground flex items-center gap-1"><MousePointerClick size={11} /> Clics</p><p className="font-bold text-sm">{(c.clicks ?? 0).toLocaleString("fr-FR")}</p></div>
                      <div><p className="text-muted-foreground flex items-center gap-1"><BarChart3 size={11} /> CTR</p><p className="font-bold text-sm">{(c.ctr ?? 0).toFixed(2)} %</p></div>
                    </div>
                  )}
                </div>
              ));
            })}
          </div>
        )}
      </div>

      {picking && conns[picking]?.accounts && (
        <AccountPicker provider={picking} accounts={conns[picking]!.accounts!} onClose={() => setPicking(null)}
          onDone={async () => { setPicking(null); const c = await load(); if (c[picking]?.status === "connected") void loadCampaigns(picking); }} />
      )}
    </DashboardLayout>
  );
}

type CatalogInfo = { status: "off" | "active" | "error"; business_name: string | null; catalog_id: string | null; catalog_name: string | null; pixel_linked: boolean; last_upload_at: string | null; last_error: string | null; products: number };
type CatalogStats = { product_count: number; last_upload: { end_time?: string; num_detected_items?: number; num_invalid_items?: number } | null };

async function catalogCall(body: Record<string, unknown>) {
  const { data, error } = await supabase.functions.invoke("meta-catalog", { body });
  let d = data as Record<string, any> | null;
  if (error && !d) { try { d = await (error as { context?: Response }).context?.json(); } catch { d = null; } }
  return d ?? { error: "Service indisponible pour le moment." };
}

/**
 * Catalogue Facebook / Instagram : les produits publiés du vendeur sont envoyés dans son catalogue Meta
 * et mis à jour chaque jour automatiquement (prix, stock, photos), pour les publicités dynamiques et la boutique Instagram.
 */
function CatalogCard({ fbConnected, loadingFb }: { fbConnected: boolean; loadingFb: boolean }) {
  const [info, setInfo] = useState<CatalogInfo | null>(null);
  const [stats, setStats] = useState<CatalogStats | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [choose, setChoose] = useState<{ id: string; name: string }[] | null>(null);

  async function load() {
    const { data } = await (supabase as any).rpc("seller_meta_catalog");
    const i = data as CatalogInfo | null;
    setInfo(i);
    if (i?.status === "active" && fbConnected) {
      const d = await catalogCall({ action: "stats" });
      if (!d.error) setStats(d as CatalogStats);
    }
  }
  useEffect(() => { if (!loadingFb) void load(); }, [loadingFb, fbConnected]);

  async function run(action: string, extra: Record<string, unknown> = {}) {
    setBusy(action);
    const d = await catalogCall({ action, ...extra });
    setBusy(null);
    if (d.choose) { setChoose(d.choose); return; }
    if (d.error) { toast.error(d.error); void load(); return; }
    setChoose(null);
    if (action === "setup") toast.success(d.pixel_linked ? "Catalogue créé et relié à votre pixel. Facebook importe vos produits (quelques minutes)." : "Catalogue créé. Facebook importe vos produits (quelques minutes).");
    if (action === "sync") toast.success("Mise à jour envoyée à Facebook.");
    if (action === "disconnect") toast.success("Synchronisation arrêtée.");
    void load();
  }
  async function stop() {
    if (!(await askConfirm({ title: "Arrêter la synchronisation ?", message: "Vos produits ne seront plus mis à jour dans Facebook. Le catalogue reste dans votre compte Meta : vous pouvez le supprimer depuis le Gestionnaire de ventes.", danger: true }))) return;
    void run("disconnect");
  }

  const active = info?.status === "active" && info.catalog_id;
  const when = (iso: string | null | undefined) => iso ? new Date(iso).toLocaleString("fr-FR", { day: "2-digit", month: "short", hour: "2-digit", minute: "2-digit" }) : "—";
  return (
    <div className="bg-card border border-border rounded-2xl p-6">
      <div className="flex items-start gap-4 mb-4">
        <div className="w-14 h-14 rounded-2xl bg-gradient-to-br from-[#1877F2] via-[#C13584] to-[#F77737] grid place-items-center text-white font-extrabold text-lg">▦</div>
        <div className="flex-1">
          <div className="flex items-center gap-2 flex-wrap">
            <h3 className="font-bold text-lg">Catalogue Facebook & Instagram</h3>
            {active && <span className="px-2 py-0.5 rounded-full bg-emerald-500/20 text-emerald-400 text-xs font-semibold flex items-center gap-1"><Check size={10} /> Actif</span>}
          </div>
          <p className="text-sm text-muted-foreground mt-1">Vos produits envoyés automatiquement dans Facebook, mis à jour chaque jour (prix, stock, photos). Pour les publicités dynamiques et la boutique Instagram.</p>
        </div>
      </div>
      {loadingFb || !info ? <div className="h-11 animate-pulse rounded-full bg-secondary" /> : !fbConnected ? (
        <p className="text-xs text-muted-foreground bg-secondary rounded-xl p-3">Connectez d'abord votre compte Facebook Ads (carte à côté) pour activer le catalogue.</p>
      ) : active ? (
        <div className="space-y-2">
          <div className="text-xs text-muted-foreground bg-secondary rounded-xl p-3 space-y-0.5">
            <p>Catalogue : <span className="font-semibold text-foreground">{info.catalog_name}</span>{info.business_name ? ` · ${info.business_name}` : ""}</p>
            <p>Produits dans Facebook : <span className="font-semibold text-foreground">{stats ? stats.product_count : "…"}</span> sur {info.products} produit{info.products > 1 ? "s" : ""} publié{info.products > 1 ? "s" : ""} avec photo</p>
            {stats?.last_upload?.num_invalid_items ? <p className="text-amber-500">{stats.last_upload.num_invalid_items} produit(s) refusé(s) par Facebook : vérifiez leurs photos et descriptions.</p> : null}
            <p>Dernière mise à jour : <span className="font-semibold text-foreground">{when(stats?.last_upload?.end_time ?? info.last_upload_at)}</span> · automatique chaque jour</p>
            <p>Pixel relié : <span className="font-semibold text-foreground">{info.pixel_linked ? "oui" : "non"}</span></p>
          </div>
          {info.last_error && <p className="text-xs text-amber-500">{info.last_error}</p>}
          <div className="flex flex-wrap gap-2">
            <a href={`https://business.facebook.com/commerce/catalogs/${info.catalog_id}/products`} target="_blank" rel="noreferrer" className="flex-1 py-2.5 rounded-full bg-gradient-primary text-black text-sm font-semibold flex items-center justify-center gap-2"><Eye size={14} /> Voir mon catalogue</a>
            <button disabled={!!busy} onClick={() => void run("sync")} className="px-4 py-2.5 rounded-full bg-secondary text-sm font-semibold disabled:opacity-60">{busy === "sync" ? "Envoi…" : "Mettre à jour maintenant"}</button>
            <button disabled={!!busy} onClick={() => void stop()} className="px-4 py-2.5 rounded-full bg-secondary text-sm font-semibold disabled:opacity-60">Arrêter</button>
          </div>
        </div>
      ) : (
        <>
          {info.last_error && <p className="mb-2 text-xs text-amber-500">{info.last_error}</p>}
          <button disabled={!!busy || info.products === 0} onClick={() => void run("setup")} className="w-full py-3 rounded-full bg-gradient-primary text-black font-semibold text-sm disabled:opacity-60">{busy === "setup" ? "Création du catalogue…" : "Activer mon catalogue"}</button>
          <p className="mt-2 text-center text-[11px] text-muted-foreground">{info.products === 0 ? "Publiez d'abord au moins un produit avec photo." : `${info.products} produit${info.products > 1 ? "s" : ""} seront envoyés. Le catalogue est créé dans votre portefeuille business Facebook.`}</p>
        </>
      )}
      {choose && (
        <Modal title="Dans quel portefeuille business ?" onClose={() => setChoose(null)}>
          <p className="text-sm text-muted-foreground">Votre compte Facebook gère plusieurs entreprises. Choisissez celle qui recevra le catalogue (de préférence celle de votre compte publicitaire).</p>
          <div className="space-y-2 max-h-72 overflow-y-auto">
            {choose.map((b) => (
              <button key={b.id} type="button" disabled={!!busy} onClick={() => void run("setup", { business_id: b.id })} className="w-full rounded-xl border border-border px-4 py-3 text-left text-sm font-semibold transition hover:border-primary disabled:opacity-60">{b.name}</button>
            ))}
          </div>
        </Modal>
      )}
    </div>
  );
}

/**
 * API Conversions de Meta : Amachia envoie depuis ses serveurs, en temps réel, au pixel du vendeur
 * les vues de produit, ajouts au panier, paiements commencés et achats (fonction « meta-capi »).
 * Rien à configurer : actif dès que Facebook Ads est connecté avec un pixel.
 */
function ConversionsCard({ fbConnected, hasPixel, loadingFb }: { fbConnected: boolean; hasPixel: boolean; loadingFb: boolean }) {
  const [info, setInfo] = useState<{ sent: Record<string, number>; last_sent_at: string | null; last_error: string | null } | null>(null);
  const [code, setCode] = useState("");
  const [testing, setTesting] = useState(false);
  const load = async () => {
    const { data } = await (supabase as any).rpc("seller_fb_amachia", { _since: new Date(Date.now() - 7 * 86400_000).toISOString() });
    setInfo(data ?? { sent: {}, last_sent_at: null, last_error: null });
  };
  useEffect(() => { if (!loadingFb && fbConnected) void load(); }, [loadingFb, fbConnected]);
  async function test() {
    const c = code.trim().toUpperCase();
    if (!/^TEST\w{1,20}$/.test(c)) return toast.error("Collez le code de test affiché par Facebook (il commence par TEST).");
    setTesting(true);
    const { data: u } = await supabase.auth.getUser();
    const { data: shop } = await (supabase as any).from("sellers").select("id").eq("owner_id", u.user?.id ?? "").maybeSingle();
    const { data: prod } = shop ? await (supabase as any).from("products").select("id").eq("seller_id", shop.id).eq("is_published", true).limit(1).maybeSingle() : { data: null };
    if (!prod) { setTesting(false); return toast.error("Publiez d'abord au moins un produit."); }
    const { data } = await supabase.functions.invoke("meta-capi", { body: { event: "ViewContent", product_id: prod.id, url: "https://amachia.com/", visitor: "test-vendeur", test_event_code: c } });
    setTesting(false);
    if ((data as { ok?: boolean })?.ok) toast.success("Événement envoyé : il apparaît dans « Tester les événements » sur Facebook d'ici une minute.");
    else toast.error("Facebook a refusé l'envoi : vérifiez le pixel choisi ou reconnectez votre compte.");
    void load();
  }
  const sent = info?.sent ?? {};
  const total = Object.values(sent).reduce((a, b) => a + b, 0);
  const active = fbConnected && hasPixel;
  const expired = !!info?.last_error && /expired|session|token|190/i.test(info.last_error);
  const L: [string, string][] = [["Vues de produit", "ViewContent"], ["Ajouts au panier", "AddToCart"], ["Paiements commencés", "InitiateCheckout"], ["Achats", "Purchase"]];
  return (
    <div className="bg-card border border-border rounded-2xl p-6 md:col-span-2">
      <div className="flex items-start gap-4 mb-4">
        <div className="w-14 h-14 rounded-2xl bg-[#1877F2] grid place-items-center text-white font-extrabold text-lg">⇄</div>
        <div className="flex-1">
          <div className="flex items-center gap-2 flex-wrap">
            <h3 className="font-bold text-lg">API Conversions (Meta)</h3>
            {loadingFb ? null : active && !expired
              ? <span className="px-2 py-0.5 rounded-full bg-emerald-500/20 text-emerald-400 text-xs font-semibold flex items-center gap-1"><Check size={10} /> Active automatiquement</span>
              : <span className="px-2 py-0.5 rounded-full bg-secondary text-muted-foreground text-xs font-semibold">Inactive</span>}
          </div>
          <p className="text-sm text-muted-foreground mt-1">Amachia envoie directement à votre pixel, depuis ses serveurs et en temps réel, chaque vue de produit, ajout au panier, paiement commencé et achat. Facebook mesure ainsi vos vraies ventes et montre vos publicités aux bons acheteurs. Rien à installer.</p>
        </div>
      </div>
      {loadingFb ? <div className="h-11 animate-pulse rounded-full bg-secondary" /> : !fbConnected ? (
        <p className="text-xs text-muted-foreground bg-secondary rounded-xl p-3">Connectez votre compte Facebook Ads : l'API Conversions s'active toute seule.</p>
      ) : !hasPixel ? (
        <p className="text-xs text-muted-foreground bg-secondary rounded-xl p-3">Aucun pixel choisi. Cliquez sur « Changer de compte » dans la carte Facebook Ads et choisissez un compte qui possède un pixel (créez-en un gratuitement dans le Gestionnaire d'événements de Facebook).</p>
      ) : (
        <div className="space-y-3">
          <div className="grid grid-cols-2 sm:grid-cols-4 gap-2">
            {L.map(([l, k]) => <div key={k} className="rounded-xl bg-secondary/60 p-2.5"><p className="text-[11px] text-muted-foreground leading-tight">{l} (7 jours)</p><p className="mt-1 font-bold tabular-nums">{info ? (sent[k] ?? 0).toLocaleString("fr-FR") : "…"}</p></div>)}
          </div>
          <p className="text-xs text-muted-foreground">{info?.last_sent_at ? `Dernier envoi reçu par Facebook : ${new Date(info.last_sent_at).toLocaleString("fr-FR", { day: "2-digit", month: "short", hour: "2-digit", minute: "2-digit" })}` : total === 0 ? "Aucun envoi pour le moment : ils commencent dès qu'un client (ayant accepté les cookies marketing) consulte vos produits." : ""}</p>
          {info?.last_error && <p className="text-xs text-amber-500">{expired ? "Votre connexion Facebook a expiré : cliquez sur « Changer de compte » dans la carte Facebook Ads pour la renouveler." : `Dernière erreur Facebook : ${info.last_error}`}</p>}
          <div className="rounded-xl border border-border p-3">
            <p className="text-sm font-semibold mb-1">Vérifier la réception</p>
            <p className="text-xs text-muted-foreground mb-2">Dans le Gestionnaire d'événements Facebook, ouvrez votre pixel, onglet « Tester les événements », copiez le code (TEST…) et collez-le ici.</p>
            <div className="flex flex-wrap gap-2">
              <input value={code} onChange={(e) => setCode(e.target.value)} placeholder="TEST12345" className="flex-1 min-w-[140px] bg-background border border-border rounded-full px-4 py-2 text-sm" />
              <button disabled={testing} onClick={() => void test()} className="px-4 py-2 rounded-full bg-gradient-primary text-black text-sm font-semibold disabled:opacity-60">{testing ? "Envoi…" : "Envoyer un test"}</button>
              <a href="https://business.facebook.com/events_manager2" target="_blank" rel="noreferrer" className="px-4 py-2 rounded-full bg-secondary text-sm font-semibold">Gestionnaire d'événements</a>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}

function AccountPicker({ provider, accounts, onClose, onDone }: { provider: Provider; accounts: Account[]; onClose: () => void; onDone: () => void }) {
  const [acc, setAcc] = useState(accounts.find((a) => a.active !== false)?.id ?? accounts[0]?.id ?? "");
  const cur = accounts.find((a) => a.id === acc);
  const [pixel, setPixel] = useState(cur?.pixels[0]?.id ?? "");
  useEffect(() => { setPixel(accounts.find((a) => a.id === acc)?.pixels[0]?.id ?? ""); }, [acc, accounts]);
  const [saving, setSaving] = useState(false);
  async function save() {
    setSaving(true);
    const { data, error } = await supabase.functions.invoke("ads-oauth", { body: { action: "select", provider, account_id: acc, pixel_id: pixel || null } });
    setSaving(false);
    if (error || (data as { error?: string })?.error) return toast.error((data as { error?: string })?.error ?? "Enregistrement impossible.");
    toast.success(`${label(provider)} Ads connecté`);
    onDone();
  }
  return (
    <Modal title={`Choisissez votre compte ${label(provider)} Ads`} onClose={onClose}>
      {accounts.length === 0 ? (
        <p className="text-sm text-muted-foreground">Aucun compte publicitaire trouvé sur ce profil {label(provider)}. Créez d'abord un compte publicitaire dans {provider === "facebook" ? "le Gestionnaire de publicités Meta" : "TikTok Ads Manager"}, puis reconnectez-vous.</p>
      ) : (
        <>
          <div className="space-y-2 max-h-72 overflow-y-auto">
            {accounts.map((a) => (
              <button key={a.id} type="button" onClick={() => setAcc(a.id)} className={`w-full rounded-xl border px-4 py-3 text-left text-sm transition ${acc === a.id ? "border-primary bg-primary/10" : "border-border hover:border-primary"}`}>
                <p className="font-semibold">{a.name}</p>
                <p className="text-xs text-muted-foreground">{[a.currency, a.active === false ? "compte inactif" : null, `${a.pixels.length} pixel${a.pixels.length > 1 ? "s" : ""}`].filter(Boolean).join(" · ")}</p>
              </button>
            ))}
          </div>
          {cur && cur.pixels.length > 1 && (
            <Field label="Pixel de suivi">
              <select value={pixel} onChange={(e) => setPixel(e.target.value)} className={inputCls}>{cur.pixels.map((px) => <option key={px.id} value={px.id}>{px.name}</option>)}</select>
            </Field>
          )}
          {cur && cur.pixels.length === 1 && <p className="text-xs text-muted-foreground">Pixel détecté automatiquement : <b className="text-foreground">{cur.pixels[0].name}</b></p>}
          {cur && cur.pixels.length === 0 && <p className="text-xs text-muted-foreground">Ce compte n'a pas encore de pixel : la connexion fonctionne quand même.</p>}
          <button disabled={!acc || saving} onClick={() => void save()} className="w-full py-3 rounded-full bg-gradient-primary text-black font-semibold disabled:opacity-60">{saving ? "Connexion…" : "Connecter ce compte"}</button>
        </>
      )}
    </Modal>
  );
}

const inputCls = "w-full bg-background border border-border rounded-xl px-4 py-3 text-sm focus:outline-none focus:border-primary";
function Field({ label, children }: { label: string; children: React.ReactNode }) {
  return <div><label className="block text-sm mb-2 font-medium">{label}</label>{children}</div>;
}
function Modal({ title, onClose, children }: { title: string; onClose: () => void; children: React.ReactNode }) {
  return (
    <div className="fixed inset-0 bg-black/60 grid place-items-center z-50 p-4 overflow-y-auto" onClick={onClose}>
      <div onClick={(e) => e.stopPropagation()} className="bg-card border border-border rounded-2xl p-6 w-full max-w-lg space-y-4 my-8">
        <div className="flex items-center justify-between">
          <h3 className="text-xl font-bold">{title}</h3>
          <button onClick={onClose} className="w-8 h-8 grid place-items-center rounded-lg hover:bg-secondary"><X size={16} /></button>
        </div>
        {children}
      </div>
    </div>
  );
}
