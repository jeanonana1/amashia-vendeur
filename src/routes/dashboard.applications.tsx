import { createFileRoute } from "@tanstack/react-router";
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
  { id: "tiktok" as const, name: "TikTok Ads", color: "bg-black border border-border", desc: "Publicités vidéo TikTok, suivi des ventes avec votre pixel TikTok.", manager: (acc: string) => `https://ads.tiktok.com/i18n/perf/campaign?aadvid=${acc}` },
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
      (["facebook", "tiktok"] as Provider[]).forEach((p) => { if (c[p]?.status === "connected") void loadCampaigns(p); });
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
    <DashboardLayout title="Applications" subtitle="Connectez vos comptes publicitaires en quelques clics">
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
      </div>

      <div className="bg-card border border-border rounded-2xl p-6">
        <div className="flex items-center justify-between mb-5">
          <h3 className="font-bold flex items-center gap-2"><Target size={18} /> Campagnes publicitaires</h3>
          <span className="text-xs text-muted-foreground">30 derniers jours · données réelles de vos comptes</span>
        </div>
        {(["facebook", "tiktok"] as Provider[]).every((p) => conns[p]?.status !== "connected") ? (
          <div className="py-12 text-center text-muted-foreground text-sm">Connectez un compte publicitaire pour voir vos campagnes ici.</div>
        ) : (
          <div className="space-y-3">
            {(["facebook", "tiktok"] as Provider[]).filter((p) => conns[p]?.status === "connected").map((p) => {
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
