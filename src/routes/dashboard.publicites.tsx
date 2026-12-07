import { createFileRoute, Link } from "@tanstack/react-router";
import { useCallback, useEffect, useMemo, useState } from "react";
import { toast } from "sonner";
import { ChevronRight, Copy, ExternalLink, RefreshCw, Target, Users, Image as ImageIcon, PlayCircle, Radio } from "lucide-react";
import { DashboardLayout } from "@/components/seller/dashboard/DashboardLayout";
import { supabase } from "@/integrations/supabase/client";
import { askConfirm } from "@/lib/dialog";

export const Route = createFileRoute("/dashboard/publicites")({
  head: () => ({ meta: [{ title: "Publicités Facebook — Amachia Seller" }, { name: "description", content: "Vos campagnes Facebook et Instagram, leurs résultats et vos ventes Amachia au même endroit." }] }),
  component: AdsManagerPage,
});

/* ───────── types (identiques à la fonction serveur « meta-ads ») ───────── */
type Stats = {
  spend: number; impressions: number; reach: number; frequency: number; clicks: number; link_clicks: number; ctr: number; cpc: number; cpm: number;
  view_content: number; add_to_cart: number; checkout: number; purchases: number; purchase_value: number; landing_views: number; messages: number;
  engagement: number; video_views: number; roas: number; cost_per_purchase: number;
};
type Day = Stats & { date: string };
type Overview = { account: { id: string; name: string; currency: string; status: number; timezone: string; amount_spent: number | null; balance: number | null }; pixel: { id: string; name: string } | null; totals: Stats; daily: Day[]; fx_to_xaf?: number };
type Campaign = { id: string; name: string; status: string; effective_status: string; objective: string; daily_budget: number | null; lifetime_budget: number | null; start_time: string | null; stop_time: string | null; stats: Stats };
type AdSet = { id: string; name: string; status: string; effective_status: string; optimization_goal: string; daily_budget: number | null; lifetime_budget: number | null; start_time: string | null; end_time: string | null; targeting: { age: string; genders: string; places: string[]; interests: string[]; advantage: boolean } | null; stats: Stats };
type Ad = { id: string; name: string; status: string; effective_status: string; preview: string | null; image: string | null; title: string | null; body: string | null; cta: string | null; link: string | null; video: boolean; stats: Stats };
type AmachiaCamp = { campaign: string; visitors: number; visits: number; carts: number; orders: number; revenue: number };
type Amachia = { totals: { visitors: number; visits: number; carts: number; orders: number; revenue: number; commission?: number }; commission_rate?: number; margin_pct?: number | null; campaigns: AmachiaCamp[]; sent: Record<string, number>; last_sent_at: string | null; last_error: string | null };

const RANGES = [
  { id: "today", label: "Aujourd'hui" }, { id: "yesterday", label: "Hier" }, { id: "7d", label: "7 jours" },
  { id: "30d", label: "30 jours" }, { id: "90d", label: "90 jours" }, { id: "month", label: "Ce mois" }, { id: "max", label: "Tout" },
] as const;
type Range = (typeof RANGES)[number]["id"];
function sinceOf(r: Range): string {
  const d = new Date(); d.setHours(0, 0, 0, 0);
  if (r === "yesterday") d.setDate(d.getDate() - 1);
  else if (r === "7d") d.setDate(d.getDate() - 7);
  else if (r === "30d") d.setDate(d.getDate() - 30);
  else if (r === "90d") d.setDate(d.getDate() - 90);
  else if (r === "month") d.setDate(1);
  else if (r === "max") return "2020-01-01T00:00:00Z";
  return d.toISOString();
}

const STATUS: Record<string, { label: string; tone: string }> = {
  ACTIVE: { label: "Active", tone: "bg-emerald-500/15 text-emerald-500" },
  PAUSED: { label: "En pause", tone: "bg-secondary text-muted-foreground" },
  CAMPAIGN_PAUSED: { label: "Campagne en pause", tone: "bg-secondary text-muted-foreground" },
  ADSET_PAUSED: { label: "Ensemble en pause", tone: "bg-secondary text-muted-foreground" },
  PENDING_REVIEW: { label: "En examen", tone: "bg-sky-500/15 text-sky-500" },
  IN_PROCESS: { label: "En traitement", tone: "bg-sky-500/15 text-sky-500" },
  DISAPPROVED: { label: "Refusée", tone: "bg-red-500/15 text-red-500" },
  WITH_ISSUES: { label: "Problème", tone: "bg-amber-500/15 text-amber-500" },
  PENDING_BILLING_INFO: { label: "Paiement requis", tone: "bg-amber-500/15 text-amber-500" },
  ARCHIVED: { label: "Archivée", tone: "bg-secondary text-muted-foreground" },
  DELETED: { label: "Supprimée", tone: "bg-secondary text-muted-foreground" },
};
const OBJECTIVE: Record<string, string> = {
  OUTCOME_SALES: "Ventes", OUTCOME_TRAFFIC: "Trafic", OUTCOME_ENGAGEMENT: "Interactions", OUTCOME_AWARENESS: "Notoriété",
  OUTCOME_LEADS: "Prospects", OUTCOME_APP_PROMOTION: "Application", CONVERSIONS: "Conversions", LINK_CLICKS: "Clics", MESSAGES: "Messages",
  POST_ENGAGEMENT: "Interactions", REACH: "Couverture", BRAND_AWARENESS: "Notoriété", VIDEO_VIEWS: "Vues de vidéo", PRODUCT_CATALOG_SALES: "Ventes catalogue",
};
const GOAL: Record<string, string> = {
  OFFSITE_CONVERSIONS: "Conversions sur le site", LINK_CLICKS: "Clics sur le lien", LANDING_PAGE_VIEWS: "Vues de la page", REACH: "Couverture",
  IMPRESSIONS: "Impressions", POST_ENGAGEMENT: "Interactions", CONVERSATIONS: "Conversations", THRUPLAY: "Vues de vidéo", VALUE: "Valeur des achats",
  LEAD_GENERATION: "Prospects", QUALITY_LEAD: "Prospects qualifiés",
};
const CTA: Record<string, string> = { SHOP_NOW: "Acheter", LEARN_MORE: "En savoir plus", ORDER_NOW: "Commander", SEND_MESSAGE: "Envoyer un message", WHATSAPP_MESSAGE: "WhatsApp", BUY_NOW: "Acheter", SIGN_UP: "S'inscrire", CONTACT_US: "Nous contacter", GET_OFFER: "Voir l'offre" };
const ACCOUNT_STATUS: Record<number, string> = { 1: "Actif", 2: "Désactivé", 3: "Paiement en attente", 7: "En examen", 8: "Paiement en attente", 9: "Délai de grâce", 100: "Fermeture en cours", 101: "Fermé" };

const nf = new Intl.NumberFormat("fr-FR");
const n = (v: number) => nf.format(Math.round(v));
const pct = (v: number) => `${v.toFixed(2).replace(".", ",")} %`;
const fcfa = (v: number) => `${nf.format(Math.round(v))} FCFA`;
function moneyFmt(cur: string) {
  try { const f = new Intl.NumberFormat("fr-FR", { style: "currency", currency: cur, maximumFractionDigits: ["XAF", "XOF", "JPY"].includes(cur) ? 0 : 2 }); return (v: number) => f.format(v); }
  catch { return (v: number) => `${nf.format(v)} ${cur}`; }
}

async function call<T>(body: Record<string, unknown>): Promise<T> {
  const { data, error } = await supabase.functions.invoke("meta-ads", { body });
  let d = data as (T & { error?: string }) | null;
  if (error && !d) { try { d = await (error as { context?: Response }).context?.json(); } catch { d = null; } }
  if (!d) throw new Error("Facebook ne répond pas pour le moment.");
  if (d.error) throw Object.assign(new Error(d.error), { notConnected: (d as { not_connected?: boolean }).not_connected });
  return d;
}

/* ───────── page ───────── */
function AdsManagerPage() {
  const [range, setRange] = useState<Range>("today");
  const [tab, setTab] = useState<"profit" | "details">("profit");
  const [ov, setOv] = useState<Overview | null>(null);
  const [am, setAm] = useState<Amachia | null>(null);
  const [err, setErr] = useState<{ msg: string; notConnected?: boolean } | null>(null);
  const [path, setPath] = useState<{ campaign?: Campaign; adset?: AdSet }>({});
  const [rows, setRows] = useState<Campaign[] | AdSet[] | Ad[] | null>(null);
  const [daily, setDaily] = useState<Day[] | null>(null);
  const [updatedAt, setUpdatedAt] = useState<Date | null>(null);
  const [loading, setLoading] = useState(false);
  const level: "campaigns" | "adsets" | "ads" = path.adset ? "ads" : path.campaign ? "adsets" : "campaigns";

  const loadAmachia = useCallback(async () => {
    const { data } = await (supabase as any).rpc("seller_fb_amachia", { _since: sinceOf(range) });
    setAm((data as Amachia) ?? null);
  }, [range]);

  const loadAll = useCallback(async (quiet = false) => {
    if (!quiet) setLoading(true);
    try {
      const focusId = path.adset?.id ?? path.campaign?.id;
      const [o, list, d] = await Promise.all([
        call<Overview>({ action: "overview", range }),
        level === "campaigns" ? call<{ items: Campaign[] }>({ action: "campaigns", range })
          : level === "adsets" ? call<{ items: AdSet[] }>({ action: "adsets", campaign_id: path.campaign!.id, range })
          : call<{ items: Ad[] }>({ action: "ads", adset_id: path.adset!.id, range }),
        focusId ? call<{ daily: Day[] }>({ action: "daily", id: focusId, range }) : Promise.resolve(null),
      ]);
      setOv(o); setRows(list.items); setDaily(d ? d.daily : o.daily); setErr(null); setUpdatedAt(new Date());
    } catch (e) {
      setErr({ msg: (e as Error).message, notConnected: (e as { notConnected?: boolean }).notConnected });
    } finally { setLoading(false); }
    void loadAmachia();
  }, [range, path, level, loadAmachia]);

  useEffect(() => { setRows(null); void loadAll(); }, [loadAll]);
  // mise à jour automatique : Facebook toutes les 5 minutes, ventes Amachia toutes les 30 secondes
  useEffect(() => {
    const a = setInterval(() => { if (document.visibilityState === "visible") void loadAll(true); }, 5 * 60_000);
    const b = setInterval(() => { if (document.visibilityState === "visible") void loadAmachia(); }, 30_000);
    return () => { clearInterval(a); clearInterval(b); };
  }, [loadAll, loadAmachia]);

  const money = useMemo(() => moneyFmt(ov?.account.currency ?? "XAF"), [ov?.account.currency]);
  const focusStats: Stats | null = path.adset ? path.adset.stats : path.campaign ? path.campaign.stats : ov?.totals ?? null;

  async function setStatus(id: string, name: string, active: boolean) {
    if (!(await askConfirm({ title: active ? `Activer « ${name} » ?` : `Mettre en pause « ${name} » ?`, message: active ? "La diffusion reprend dans Facebook et le budget recommence à être dépensé." : "La diffusion s'arrête dans Facebook. Vous pourrez la réactiver à tout moment.", danger: !active }))) return;
    try { await call({ action: "set_status", id, status: active ? "ACTIVE" : "PAUSED" }); toast.success(active ? "Activée dans Facebook" : "Mise en pause dans Facebook"); void loadAll(true); }
    catch (e) { toast.error((e as Error).message); }
  }
  async function setBudget(id: string, value: number) {
    try { await call({ action: "set_budget", id, daily_budget: value }); toast.success("Budget mis à jour dans Facebook"); void loadAll(true); }
    catch (e) { toast.error((e as Error).message); }
  }

  if (err?.notConnected) return (
    <DashboardLayout title="Publicités Facebook" subtitle="Vos campagnes Facebook et Instagram">
      <div className="bg-card border border-border rounded-2xl p-8 text-center space-y-3">
        <Target className="mx-auto text-primary" size={32} />
        <p className="font-bold text-lg">Connectez votre compte Facebook Ads</p>
        <p className="text-sm text-muted-foreground max-w-md mx-auto">Une fois connecté, vous verrez ici vos campagnes, ensembles de publicités et publicités, avec leurs résultats et vos ventes Amachia.</p>
        <Link to="/dashboard/applications" className="inline-flex px-5 py-3 rounded-full bg-gradient-primary text-black font-semibold text-sm">Connecter Facebook Ads</Link>
      </div>
    </DashboardLayout>
  );

  return (
    <DashboardLayout title="Publicités Facebook" subtitle="Vos campagnes Facebook et Instagram, et ce qu'elles rapportent sur Amachia">
      {/* compte + période */}
      <div className="flex flex-wrap items-center gap-3 mb-5">
        <div className="flex-1 min-w-[220px]">
          <p className="font-bold">{ov?.account.name ?? "Compte publicitaire"}</p>
          <p className="text-xs text-muted-foreground">
            {ov ? [ov.account.currency, ACCOUNT_STATUS[ov.account.status] ?? null, ov.pixel ? `Pixel : ${ov.pixel.name}` : "Aucun pixel", ov.account.amount_spent != null ? `Dépensé depuis l'ouverture : ${money(ov.account.amount_spent)}` : null].filter(Boolean).join(" · ") : "Chargement…"}
          </p>
        </div>
        <button onClick={() => void loadAll()} className="flex items-center gap-1.5 text-xs text-muted-foreground hover:text-foreground">
          <RefreshCw size={13} className={loading ? "animate-spin" : ""} /> {updatedAt ? `Mis à jour à ${updatedAt.toLocaleTimeString("fr-FR", { hour: "2-digit", minute: "2-digit" })}` : "Actualiser"}
        </button>
      </div>
      <div className="flex gap-1.5 overflow-x-auto pb-1 mb-5 -mx-1 px-1">
        {RANGES.map((r) => (
          <button key={r.id} onClick={() => setRange(r.id)} className={`shrink-0 px-3.5 py-1.5 rounded-full text-sm font-medium border transition ${range === r.id ? "bg-gradient-primary text-black border-transparent" : "border-border text-muted-foreground hover:text-foreground"}`}>{r.label}</button>
        ))}
      </div>

      {err && <p className="mb-5 rounded-xl bg-amber-500/10 border border-amber-500/30 p-3 text-sm">{err.msg}</p>}

      {/* onglets : la rentabilité d'abord, le détail ensuite */}
      <div className="flex gap-1 mb-5 border-b border-border">
        {([["profit", "Suis-je rentable ?"], ["details", "Campagnes en détail"]] as const).map(([id, label]) => (
          <button key={id} onClick={() => { setTab(id); if (id === "profit") setPath({}); }}
            className={`px-4 py-2.5 text-sm font-semibold border-b-2 -mb-px transition ${tab === id ? "border-[#FF6800] text-foreground" : "border-transparent text-muted-foreground hover:text-foreground"}`}>{label}</button>
        ))}
      </div>

      {tab === "profit" ? (
        <ProfitView ov={ov} am={am} campaigns={level === "campaigns" ? (rows as Campaign[] | null) : null} rangeLabel={RANGES.find((r) => r.id === range)!.label}
          onSaved={() => void loadAmachia()} onOpenCampaign={(c) => { setTab("details"); setPath({ campaign: c }); }} />
      ) : (<>

      {/* fil d'Ariane */}
      <nav className="flex flex-wrap items-center gap-1 text-sm mb-4">
        <button onClick={() => setPath({})} className={level === "campaigns" ? "font-bold" : "text-primary hover:underline"}>Toutes les campagnes</button>
        {path.campaign && <><ChevronRight size={14} className="text-muted-foreground" /><button onClick={() => setPath({ campaign: path.campaign })} className={level === "adsets" ? "font-bold" : "text-primary hover:underline"}>{path.campaign.name}</button></>}
        {path.adset && <><ChevronRight size={14} className="text-muted-foreground" /><span className="font-bold">{path.adset.name}</span></>}
      </nav>

      {/* indicateurs Facebook */}
      <KpiGrid s={focusStats} money={money} />

      {/* courbe jour par jour */}
      <DailyChart days={daily} money={money} />

      {/* ce qu'Amachia a mesuré + envoyé à Facebook */}
      {level === "campaigns" && <AmachiaBlock am={am} />}

      {/* liste du niveau en cours */}
      <div className="bg-card border border-border rounded-2xl p-4 sm:p-6 mb-6">
        <h3 className="font-bold mb-4 flex items-center gap-2">
          {level === "campaigns" ? <><Target size={18} /> Campagnes</> : level === "adsets" ? <><Users size={18} /> Ensembles de publicités</> : <><ImageIcon size={18} /> Publicités</>}
          {rows && <span className="text-xs font-normal text-muted-foreground">({rows.length})</span>}
        </h3>
        {!rows ? <div className="space-y-2">{[0, 1, 2].map((i) => <div key={i} className="h-16 animate-pulse rounded-xl bg-secondary" />)}</div>
          : rows.length === 0 ? <p className="py-10 text-center text-sm text-muted-foreground">{level === "campaigns" ? "Aucune campagne sur ce compte." : level === "adsets" ? "Aucun ensemble de publicités dans cette campagne." : "Aucune publicité dans cet ensemble."}</p>
          : level === "ads" ? (
            <div className="grid gap-4 md:grid-cols-2">{(rows as Ad[]).map((ad) => <AdCard key={ad.id} ad={ad} money={money} onToggle={(on) => void setStatus(ad.id, ad.name, on)} />)}</div>
          ) : (
            <div className="space-y-3">
              {(rows as (Campaign | AdSet)[]).map((r) => (
                <EntityRow key={r.id} r={r} level={level} money={money} amachia={level === "campaigns" ? matchAmachia(am, r as Campaign) : null}
                  onOpen={() => setPath(level === "campaigns" ? { campaign: r as Campaign } : { campaign: path.campaign, adset: r as AdSet })}
                  onToggle={(on) => void setStatus(r.id, r.name, on)} onBudget={(v) => void setBudget(r.id, v)} />
              ))}
            </div>
          )}
      </div>

      <UrlHelp />
      </>)}
    </DashboardLayout>
  );
}

function matchAmachia(am: Amachia | null, c: Campaign): AmachiaCamp | null {
  if (!am) return null;
  const key = (s: string) => s.trim().toLowerCase();
  return am.campaigns.find((x) => x.campaign === c.id || key(x.campaign) === key(c.name)) ?? null;
}

/* ───────── indicateurs ───────── */
function KpiGrid({ s, money }: { s: Stats | null; money: (v: number) => string }) {
  const items: { label: string; value: string; hint?: string; strong?: boolean }[] = s ? [
    { label: "Dépenses", value: money(s.spend), strong: true },
    { label: "Impressions", value: n(s.impressions), hint: "Nombre de fois où vos publicités ont été affichées" },
    { label: "Couverture", value: n(s.reach), hint: "Nombre de personnes différentes qui ont vu vos publicités" },
    { label: "Fréquence", value: s.frequency.toFixed(2).replace(".", ","), hint: "Nombre moyen d'affichages par personne" },
    { label: "Clics sur le lien", value: n(s.link_clicks) },
    { label: "Taux de clic (CTR)", value: pct(s.ctr) },
    { label: "Coût par clic", value: s.cpc ? money(s.cpc) : "—" },
    { label: "Coût pour 1 000 vues", value: s.cpm ? money(s.cpm) : "—" },
    { label: "Vues de produit", value: n(s.view_content) },
    { label: "Ajouts au panier", value: n(s.add_to_cart), strong: true },
    { label: "Paiements commencés", value: n(s.checkout) },
    { label: "Achats", value: n(s.purchases), strong: true },
    { label: "Valeur des achats", value: money(s.purchase_value) },
    { label: "Coût par achat", value: s.cost_per_purchase ? money(s.cost_per_purchase) : "—" },
    { label: "ROAS", value: s.roas ? `${s.roas.toFixed(2).replace(".", ",")} ×` : "—", hint: "Ce que rapporte 1 dépensé en publicité" },
    { label: "Conversations", value: n(s.messages), hint: "Conversations Messenger / WhatsApp lancées" },
  ] : [];
  return (
    <div className="grid grid-cols-2 sm:grid-cols-4 lg:grid-cols-8 gap-2.5 mb-6">
      {!s ? Array.from({ length: 8 }).map((_, i) => <div key={i} className="h-[74px] animate-pulse rounded-xl bg-secondary" />) : items.map((k) => (
        <div key={k.label} title={k.hint} className={`rounded-xl border p-3 ${k.strong ? "border-primary/40 bg-primary/5" : "border-border bg-card"}`}>
          <p className="text-[11px] text-muted-foreground leading-tight">{k.label}</p>
          <p className="mt-1 font-bold text-base tabular-nums truncate">{k.value}</p>
        </div>
      ))}
    </div>
  );
}

/* ───────── courbe jour par jour (une seule mesure à la fois, un seul axe) ───────── */
const SERIES: { key: keyof Stats; label: string; money?: boolean }[] = [
  { key: "spend", label: "Dépenses", money: true }, { key: "impressions", label: "Impressions" }, { key: "reach", label: "Couverture" },
  { key: "link_clicks", label: "Clics" }, { key: "add_to_cart", label: "Ajouts au panier" }, { key: "purchases", label: "Achats" },
];
function DailyChart({ days, money }: { days: Day[] | null; money: (v: number) => string }) {
  const [metric, setMetric] = useState<keyof Stats>("spend");
  const [hover, setHover] = useState<number | null>(null);
  const serie = SERIES.find((s) => s.key === metric)!;
  const fmt = (v: number) => (serie.money ? money(v) : n(v));
  const W = 720, H = 200, PL = 8, PB = 22, PT = 10;
  const vals = (days ?? []).map((d) => Number(d[metric]) || 0);
  const max = Math.max(1, ...vals);
  const step = vals.length ? (W - PL * 2) / vals.length : 0;
  const bw = Math.max(2, Math.min(28, step - 2));
  const y = (v: number) => PT + (H - PT - PB) * (1 - v / max);
  const dayLabel = (iso: string) => new Date(`${iso}T12:00:00`).toLocaleDateString("fr-FR", { day: "2-digit", month: "short" });
  return (
    <div className="bg-card border border-border rounded-2xl p-4 sm:p-6 mb-6">
      <div className="flex flex-wrap items-center gap-2 mb-4">
        <h3 className="font-bold flex-1">Jour par jour</h3>
        <div className="flex gap-1 overflow-x-auto">
          {SERIES.map((s) => <button key={s.key} onClick={() => setMetric(s.key)} className={`shrink-0 px-2.5 py-1 rounded-full text-xs font-medium ${metric === s.key ? "bg-foreground text-background" : "text-muted-foreground hover:text-foreground"}`}>{s.label}</button>)}
        </div>
      </div>
      {!days ? <div className="h-[200px] animate-pulse rounded-xl bg-secondary" /> : !days.length ? <p className="py-16 text-center text-sm text-muted-foreground">Aucune diffusion sur cette période.</p> : (
        <div className="relative">
          <svg viewBox={`0 0 ${W} ${H}`} className="w-full h-[200px]" preserveAspectRatio="none" onMouseLeave={() => setHover(null)} role="img" aria-label={`${serie.label} jour par jour`}>
            {[0.25, 0.5, 0.75, 1].map((t) => <line key={t} x1={PL} x2={W - PL} y1={y(max * t)} y2={y(max * t)} stroke="currentColor" className="text-border" strokeWidth={1} vectorEffect="non-scaling-stroke" />)}
            <line x1={PL} x2={W - PL} y1={H - PB} y2={H - PB} stroke="currentColor" className="text-muted-foreground/40" strokeWidth={1} vectorEffect="non-scaling-stroke" />
            {vals.map((v, i) => {
              const x = PL + i * step + (step - bw) / 2, top = y(v), h = Math.max(0, H - PB - top);
              return (
                <g key={i} onMouseEnter={() => setHover(i)} onClick={() => setHover(i)}>
                  <rect x={PL + i * step} y={PT} width={step} height={H - PT - PB} fill="transparent" />
                  <path d={h > 4 ? `M${x},${H - PB} V${top + 4} Q${x},${top} ${x + 4},${top} H${x + bw - 4} Q${x + bw},${top} ${x + bw},${top + 4} V${H - PB} Z` : `M${x},${H - PB} V${top} H${x + bw} V${H - PB} Z`}
                    fill="#FF6800" opacity={hover == null || hover === i ? 1 : 0.45} />
                </g>
              );
            })}
          </svg>
          <div className="flex justify-between text-[10px] text-muted-foreground mt-1">
            <span>{dayLabel(days[0].date)}</span>{days.length > 2 && <span>{dayLabel(days[Math.floor(days.length / 2)].date)}</span>}<span>{dayLabel(days[days.length - 1].date)}</span>
          </div>
          <p className="absolute top-0 right-0 text-[10px] text-muted-foreground">max {fmt(max)}</p>
          {hover != null && days[hover] && (
            <div className="pointer-events-none absolute -top-2 rounded-lg border border-border bg-popover px-3 py-2 text-xs shadow-lg" style={{ left: `clamp(0px, calc(${((hover + 0.5) / days.length) * 100}% - 70px), calc(100% - 140px))` }}>
              <p className="font-semibold">{new Date(`${days[hover].date}T12:00:00`).toLocaleDateString("fr-FR", { weekday: "short", day: "numeric", month: "long" })}</p>
              <p className="text-muted-foreground">{serie.label} : <span className="font-semibold text-foreground">{fmt(vals[hover])}</span></p>
            </div>
          )}
        </div>
      )}
    </div>
  );
}

/* ───────── Amachia ↔ Facebook ───────── */
function AmachiaBlock({ am }: { am: Amachia | null }) {
  const sent = am?.sent ?? {};
  const total = Object.values(sent).reduce((s, v) => s + v, 0);
  return (
    <div className="grid gap-4 lg:grid-cols-2 mb-6">
      <div className="bg-card border border-border rounded-2xl p-4 sm:p-6">
        <h3 className="font-bold mb-1">Sur Amachia (visiteurs venus de Facebook)</h3>
        <p className="text-xs text-muted-foreground mb-4">Mesuré par Amachia, mis à jour toutes les 30 secondes.</p>
        <div className="grid grid-cols-3 sm:grid-cols-5 gap-2">
          {[["Visiteurs", am ? n(am.totals.visitors) : "…"], ["Visites", am ? n(am.totals.visits) : "…"], ["Ajouts au panier", am ? n(am.totals.carts) : "…"], ["Commandes", am ? n(am.totals.orders) : "…"], ["Chiffre d'affaires", am ? fcfa(am.totals.revenue) : "…"]].map(([l, v]) => (
            <div key={l} className="rounded-xl bg-secondary/60 p-2.5"><p className="text-[11px] text-muted-foreground leading-tight">{l}</p><p className="mt-1 font-bold text-sm tabular-nums">{v}</p></div>
          ))}
        </div>
      </div>
      <div className="bg-card border border-border rounded-2xl p-4 sm:p-6">
        <h3 className="font-bold mb-1 flex items-center gap-2"><Radio size={16} className={total ? "text-emerald-500" : "text-muted-foreground"} /> Envoyé à Facebook en temps réel</h3>
        <p className="text-xs text-muted-foreground mb-4">Amachia transmet à votre pixel chaque vue de produit, ajout au panier, début de paiement et achat (clients ayant accepté les cookies publicitaires). Facebook optimise ainsi vos publicités sur vos vraies ventes.</p>
        <div className="grid grid-cols-2 sm:grid-cols-4 gap-2">
          {[["Vues de produit", "ViewContent"], ["Ajouts au panier", "AddToCart"], ["Paiements commencés", "InitiateCheckout"], ["Achats", "Purchase"]].map(([l, k]) => (
            <div key={k} className="rounded-xl bg-secondary/60 p-2.5"><p className="text-[11px] text-muted-foreground leading-tight">{l}</p><p className="mt-1 font-bold text-sm tabular-nums">{am ? n(sent[k] ?? 0) : "…"}</p></div>
          ))}
        </div>
        <p className="mt-3 text-[11px] text-muted-foreground">{am?.last_sent_at ? `Dernier envoi : ${new Date(am.last_sent_at).toLocaleString("fr-FR", { day: "2-digit", month: "short", hour: "2-digit", minute: "2-digit" })}` : "Aucun envoi pour le moment : il faut un pixel choisi dans Applications."}</p>
        {am?.last_error && <p className="mt-1 text-[11px] text-amber-500">Dernière erreur Facebook : {am.last_error}</p>}
      </div>
    </div>
  );
}

/* ───────── ligne campagne / ensemble ───────── */
function Toggle({ on, onChange }: { on: boolean; onChange: (v: boolean) => void }) {
  return (
    <button type="button" role="switch" aria-checked={on} onClick={(e) => { e.stopPropagation(); onChange(!on); }}
      className={`relative h-6 w-11 shrink-0 rounded-full transition ${on ? "bg-[#FF6800]" : "bg-secondary border border-border"}`}>
      <span className={`absolute top-0.5 h-5 w-5 rounded-full bg-white shadow transition-all ${on ? "left-[22px]" : "left-0.5"}`} />
    </button>
  );
}
function StatusBadge({ s }: { s: string }) {
  const x = STATUS[s] ?? { label: s.toLowerCase().replace(/_/g, " "), tone: "bg-secondary text-muted-foreground" };
  return <span className={`px-2 py-0.5 rounded-full text-[11px] font-semibold ${x.tone}`}>{x.label}</span>;
}
function Metric({ label, value }: { label: string; value: string }) {
  return <div className="min-w-0"><p className="text-[10px] text-muted-foreground leading-tight">{label}</p><p className="text-sm font-semibold tabular-nums truncate">{value}</p></div>;
}
function EntityRow({ r, level, money, amachia, onOpen, onToggle, onBudget }: {
  r: Campaign | AdSet; level: "campaigns" | "adsets"; money: (v: number) => string; amachia: AmachiaCamp | null;
  onOpen: () => void; onToggle: (on: boolean) => void; onBudget: (v: number) => void;
}) {
  const [editing, setEditing] = useState(false);
  const [val, setVal] = useState(String(r.daily_budget ?? ""));
  const s = r.stats;
  const sub = level === "campaigns" ? OBJECTIVE[(r as Campaign).objective] ?? (r as Campaign).objective : GOAL[(r as AdSet).optimization_goal] ?? (r as AdSet).optimization_goal;
  const t = level === "adsets" ? (r as AdSet).targeting : null;
  return (
    <div onClick={onOpen} className="cursor-pointer rounded-xl border border-border p-3 sm:p-4 transition hover:border-primary">
      <div className="flex items-start gap-3">
        <Toggle on={r.status === "ACTIVE"} onChange={onToggle} />
        <div className="min-w-0 flex-1">
          <div className="flex flex-wrap items-center gap-2">
            <p className="font-bold truncate">{r.name}</p>
            <StatusBadge s={r.effective_status} />
          </div>
          <p className="text-xs text-muted-foreground mt-0.5">
            {[sub, r.daily_budget ? `Budget : ${money(r.daily_budget)} / jour` : r.lifetime_budget ? `Budget total : ${money(r.lifetime_budget)}` : level === "campaigns" ? "Budget géré par les ensembles" : null].filter(Boolean).join(" · ")}
            {r.daily_budget != null && !editing && <button onClick={(e) => { e.stopPropagation(); setEditing(true); }} className="ml-2 text-primary hover:underline">Modifier</button>}
          </p>
          {editing && (
            <div onClick={(e) => e.stopPropagation()} className="mt-2 flex flex-wrap items-center gap-2">
              <input type="number" min={1} value={val} onChange={(e) => setVal(e.target.value)} className="w-32 bg-background border border-border rounded-lg px-3 py-1.5 text-sm" />
              <span className="text-xs text-muted-foreground">par jour</span>
              <button onClick={() => { const v = Number(val); if (v > 0) { onBudget(v); setEditing(false); } }} className="px-3 py-1.5 rounded-full bg-gradient-primary text-black text-xs font-semibold">Enregistrer</button>
              <button onClick={() => setEditing(false)} className="px-3 py-1.5 rounded-full bg-secondary text-xs font-semibold">Annuler</button>
            </div>
          )}
          {t && <p className="text-xs text-muted-foreground mt-1">Cible : {[t.age, t.genders, t.places.length ? t.places.join(", ") : null, t.interests.length ? `intérêts : ${t.interests.slice(0, 4).join(", ")}` : null, t.advantage ? "audience Advantage+" : null].filter(Boolean).join(" · ")}</p>}
        </div>
        <ChevronRight size={18} className="shrink-0 text-muted-foreground mt-1" />
      </div>
      <div className="mt-3 grid grid-cols-3 sm:grid-cols-5 lg:grid-cols-9 gap-x-3 gap-y-2 pl-14">
        <Metric label="Dépenses" value={money(s.spend)} />
        <Metric label="Impressions" value={n(s.impressions)} />
        <Metric label="Couverture" value={n(s.reach)} />
        <Metric label="Clics" value={n(s.link_clicks)} />
        <Metric label="CTR" value={pct(s.ctr)} />
        <Metric label="Ajouts panier" value={n(s.add_to_cart)} />
        <Metric label="Achats" value={n(s.purchases)} />
        <Metric label="Coût / achat" value={s.cost_per_purchase ? money(s.cost_per_purchase) : "—"} />
        <Metric label="ROAS" value={s.roas ? `${s.roas.toFixed(2).replace(".", ",")} ×` : "—"} />
      </div>
      {amachia && (
        <div className="mt-3 ml-14 rounded-lg bg-primary/5 border border-primary/20 px-3 py-2 text-xs">
          <span className="font-semibold">Sur Amachia :</span> {n(amachia.visitors)} visiteurs · {n(amachia.carts)} ajouts au panier · {n(amachia.orders)} commande{amachia.orders > 1 ? "s" : ""} · {fcfa(amachia.revenue)}
        </div>
      )}
    </div>
  );
}

/* ───────── publicité ───────── */
function AdCard({ ad, money, onToggle }: { ad: Ad; money: (v: number) => string; onToggle: (on: boolean) => void }) {
  const s = ad.stats;
  return (
    <div className="rounded-xl border border-border overflow-hidden flex flex-col">
      <div className="flex items-center gap-3 p-3 border-b border-border">
        <Toggle on={ad.status === "ACTIVE"} onChange={onToggle} />
        <p className="font-bold truncate flex-1">{ad.name}</p>
        <StatusBadge s={ad.effective_status} />
      </div>
      <div className="flex gap-3 p-3">
        <div className="relative w-28 h-28 shrink-0 rounded-lg bg-secondary overflow-hidden">
          {ad.image ? <img src={ad.image} alt="" className="w-full h-full object-cover" loading="lazy" /> : <ImageIcon className="m-auto mt-10 text-muted-foreground" size={24} />}
          {ad.video && <PlayCircle className="absolute inset-0 m-auto text-white drop-shadow" size={32} />}
        </div>
        <div className="min-w-0 flex-1 text-sm">
          {ad.body && <p className="line-clamp-3 text-muted-foreground">{ad.body}</p>}
          {ad.title && <p className="font-semibold mt-1 line-clamp-1">{ad.title}</p>}
          <div className="mt-2 flex flex-wrap gap-2 text-xs">
            {ad.cta && <span className="px-2 py-0.5 rounded bg-secondary font-medium">{CTA[ad.cta] ?? ad.cta.replace(/_/g, " ").toLowerCase()}</span>}
            {ad.preview && <a href={ad.preview} target="_blank" rel="noreferrer" className="text-primary hover:underline flex items-center gap-1">Aperçu <ExternalLink size={11} /></a>}
          </div>
        </div>
      </div>
      <div className="grid grid-cols-4 gap-x-3 gap-y-2 px-3 pb-3 mt-auto">
        <Metric label="Dépenses" value={money(s.spend)} />
        <Metric label="Impressions" value={n(s.impressions)} />
        <Metric label="Couverture" value={n(s.reach)} />
        <Metric label="CTR" value={pct(s.ctr)} />
        <Metric label="Clics" value={n(s.link_clicks)} />
        <Metric label="Ajouts panier" value={n(s.add_to_cart)} />
        <Metric label="Achats" value={n(s.purchases)} />
        <Metric label="ROAS" value={s.roas ? `${s.roas.toFixed(2).replace(".", ",")} ×` : "—"} />
      </div>
    </div>
  );
}

/* ───────── paramètres d'URL ───────── */
function UrlHelp() {
  const params = "utm_source=facebook&utm_medium=paid&utm_campaign={{campaign.id}}&utm_content={{ad.id}}";
  return (
    <div className="bg-card border border-border rounded-2xl p-4 sm:p-6">
      <h3 className="font-bold mb-1">Relier chaque vente Amachia à sa campagne</h3>
      <p className="text-sm text-muted-foreground mb-3">Dans le Gestionnaire de publicités Facebook, au niveau de chaque publicité, collez ce texte dans <b>Paramètres d'URL</b> (section « Suivi »). Les ventes Amachia s'afficheront alors sous la bonne campagne.</p>
      <div className="flex items-center gap-2 rounded-xl bg-secondary p-3">
        <code className="text-xs break-all flex-1">{params}</code>
        <button onClick={() => { void navigator.clipboard.writeText(params); toast.success("Copié"); }} className="shrink-0 p-2 rounded-lg hover:bg-background" aria-label="Copier"><Copy size={15} /></button>
      </div>
    </div>
  );
}

/* ───────── onglet « Suis-je rentable ? » : la réponse en un coup d'œil, en francs CFA ───────── */
function ProfitView({ ov, am, campaigns, rangeLabel, onSaved, onOpenCampaign }: {
  ov: Overview | null; am: Amachia | null; campaigns: Campaign[] | null; rangeLabel: string; onSaved: () => void; onOpenCampaign: (c: Campaign) => void;
}) {
  const [editMargin, setEditMargin] = useState(false);
  const [keep, setKeep] = useState("");
  if (!ov || !am) return <div className="space-y-3">{[0, 1, 2].map((i) => <div key={i} className="h-28 animate-pulse rounded-2xl bg-secondary" />)}</div>;

  const fx = ov.fx_to_xaf ?? (ov.account.currency === "XAF" ? 1 : 0);
  const spend = ov.totals.spend * fx;
  const sales = am.totals.revenue;
  const orders = am.totals.orders;
  const commission = am.totals.commission ?? Math.round(sales * (am.commission_rate ?? 10) / 100);
  const cRate = (am.commission_rate ?? 10) / 100;
  const margin = am.margin_pct;
  const m = margin != null ? margin / 100 : null;
  const goods = m != null ? Math.round(sales * (1 - m)) : null;
  const profit = goods != null ? sales - commission - goods - spend : null;
  const breakEven = m != null && m - cRate > 0 ? 1 / (m - cRate) : null; // ventes nécessaires pour 1 FCFA de pub
  const per1000 = spend > 0 ? (sales / spend) * 1000 : null;
  const costPerOrder = orders > 0 && spend > 0 ? spend / orders : null;
  const early = spend > 0 && spend < 3000 && orders === 0;

  async function saveMargin() {
    const v = Number(keep.replace(/\s/g, ""));
    if (!(v >= 0 && v <= 10000)) return toast.error("Indiquez un montant entre 0 et 10 000 FCFA.");
    const { error } = await (supabase as any).rpc("seller_set_ad_margin", { _pct: v / 100 });
    if (error) return toast.error("Enregistrement impossible.");
    toast.success("Marge enregistrée"); setEditMargin(false); onSaved();
  }

  // verdict
  type V = { tone: "good" | "bad" | "wait" | "none"; title: string; text: string };
  let v: V;
  if (spend === 0 && sales === 0) v = { tone: "none", title: "Aucune publicité n'a tourné", text: `Aucune dépense publicitaire et aucune vente venue de Facebook (${rangeLabel.toLowerCase()}). Activez une campagne pour commencer à mesurer.` };
  else if (spend === 0) v = { tone: "good", title: "Ventes gratuites depuis Facebook", text: `Sans dépenser en publicité, Facebook vous a apporté ${orders} commande${orders > 1 ? "s" : ""} pour ${fcfa(sales)}.` };
  else if (profit == null) v = { tone: "wait", title: "Indiquez votre marge pour avoir la réponse", text: "Amachia connaît vos ventes, la commission et vos dépenses publicitaires. Il manque seulement ce que vous coûtent vos produits (une seule question, ci-dessous)." };
  else if (early) v = { tone: "wait", title: "Encore trop tôt pour juger", text: `Vous avez dépensé ${fcfa(spend)} pour l'instant. Une publicité a besoin de 2 à 3 jours et d'un peu de budget pour trouver ses acheteurs : regardez à nouveau sur « 7 jours ».` };
  else if (profit > 0) v = { tone: "good", title: "Oui, vos publicités sont rentables", text: `Vous gagnez ${fcfa(profit)} (${rangeLabel.toLowerCase()}), une fois payés la publicité, vos produits et la commission Amachia.` };
  else v = { tone: "bad", title: orders === 0 ? "Pas encore rentable : aucune vente pour l'instant" : "Pas encore rentable", text: `Pour l'instant vous perdez ${fcfa(-profit)} (${rangeLabel.toLowerCase()}) : vos publicités coûtent plus que ce qu'elles vous font gagner.` };
  const toneCls = { good: "border-emerald-500/40 bg-emerald-500/10", bad: "border-red-500/40 bg-red-500/10", wait: "border-amber-500/40 bg-amber-500/10", none: "border-border bg-card" }[v.tone];
  const icon = { good: "✅", bad: "⚠️", wait: "⏳", none: "💤" }[v.tone];

  // conseils simples, déduits des chiffres
  const t = ov.totals, tips: string[] = [];
  if (!ov.pixel) tips.push("Aucun pixel n'est relié : choisissez-en un dans Applications, sinon Facebook ne sait pas qui achète et ne peut pas trouver d'acheteurs.");
  if (t.impressions > 1000 && t.ctr < 1) tips.push(`Peu de personnes cliquent (${pct(t.ctr)} des personnes qui voient la publicité). Changez la photo ou le texte : montrez le produit en grand, le prix et un avantage clair.`);
  if (t.link_clicks >= 20 && am.totals.carts === 0) tips.push("Des personnes cliquent mais n'ajoutent rien au panier : vérifiez la page produit (photos, description, prix, frais de livraison).");
  if (am.totals.carts > 0 && orders === 0) tips.push(`${am.totals.carts} ajout${am.totals.carts > 1 ? "s" : ""} au panier mais aucune commande : le prix total ou la livraison freinent peut-être. Un petit coupon de réduction peut aider.`);
  if (t.frequency > 3) tips.push(`Les mêmes personnes voient votre publicité ${t.frequency.toFixed(1).replace(".", ",")} fois en moyenne : elles s'en lassent. Changez le visuel ou élargissez la cible.`);
  if (v.tone === "good" && spend > 0) tips.push("C'est rentable : augmentez le budget petit à petit (environ +20 % tous les 3 jours) pour vendre plus sans casser les résultats.");
  if (v.tone === "bad" && orders > 0 && breakEven) tips.push("Gardez les campagnes en vert ci-dessous et mettez en pause celles en rouge : le budget ira là où ça vend.");
  if (v.tone === "bad" && orders === 0 && spend >= 5000) tips.push("Aucune vente malgré la dépense : mettez la campagne en pause et revoyez le produit mis en avant, le prix ou le visuel avant de relancer.");
  if (!tips.length && spend > 0) tips.push("Continuez ainsi et revenez demain : les chiffres deviennent fiables après quelques jours.");

  // campagnes : rentable ou non, en FCFA
  const byCampaign = (campaigns ?? []).filter((c) => c.stats.spend > 0 || c.stats.purchases > 0).map((c) => {
    const a = am.campaigns.find((x) => x.campaign === c.id || x.campaign.trim().toLowerCase() === c.name.trim().toLowerCase());
    const cSales = a ? a.revenue : c.stats.purchase_value * fx;
    const cSpend = c.stats.spend * fx;
    const cProfit = m != null ? cSales * (m - cRate) - cSpend : null;
    return { c, cSales, cSpend, cProfit, cOrders: a ? a.orders : c.stats.purchases };
  }).sort((x, y) => (y.cProfit ?? y.cSales - y.cSpend) - (x.cProfit ?? x.cSales - x.cSpend));

  const steps: [string, number | null, string][] = [
    ["Ventes venues de Facebook", sales, "text-foreground"],
    ["Commission Amachia", -commission, "text-muted-foreground"],
    ["Coût de vos produits", goods != null ? -goods : null, "text-muted-foreground"],
    ["Publicité Facebook", -spend, "text-muted-foreground"],
  ];

  return (
    <div className="space-y-5">
      {/* verdict */}
      <div className={`rounded-2xl border-2 p-5 sm:p-6 ${toneCls}`}>
        <p className="text-xs font-semibold uppercase tracking-wide text-muted-foreground">{rangeLabel}</p>
        <div className="mt-1 flex items-start gap-3">
          <span className="text-3xl leading-none" aria-hidden>{icon}</span>
          <div className="min-w-0">
            <h2 className="text-xl sm:text-2xl font-extrabold">{v.title}</h2>
            <p className="mt-1 text-sm sm:text-base">{v.text}</p>
          </div>
        </div>
        {profit != null && spend > 0 && (
          <p className={`mt-4 text-3xl sm:text-4xl font-extrabold tabular-nums ${profit >= 0 ? "text-emerald-500" : "text-red-500"}`}>{profit >= 0 ? "+" : "−"}{fcfa(Math.abs(profit))}</p>
        )}
        {fx === 0 && <p className="mt-2 text-xs text-amber-500">La devise de votre compte publicitaire ({ov.account.currency}) n'a pas pu être convertie en FCFA : le calcul est approximatif.</p>}
      </div>

      {/* le calcul, ligne par ligne */}
      <div className="bg-card border border-border rounded-2xl p-5 sm:p-6">
        <h3 className="font-bold mb-3">Le calcul, en clair</h3>
        <div className="divide-y divide-border text-sm">
          {steps.map(([label, val, cls]) => (
            <div key={label} className="flex items-center justify-between py-2.5 gap-3">
              <span>{label}</span>
              <span className={`font-semibold tabular-nums ${cls}`}>{val == null ? "à indiquer ↓" : `${val < 0 ? "− " : ""}${fcfa(Math.abs(val))}`}</span>
            </div>
          ))}
          <div className="flex items-center justify-between py-3 gap-3 text-base">
            <span className="font-bold">Ce qu'il vous reste</span>
            <span className={`font-extrabold tabular-nums ${profit == null ? "text-muted-foreground" : profit >= 0 ? "text-emerald-500" : "text-red-500"}`}>{profit == null ? "—" : `${profit < 0 ? "− " : ""}${fcfa(Math.abs(profit))}`}</span>
          </div>
        </div>
        <p className="mt-2 text-[11px] text-muted-foreground">Ventes : commandes Amachia non annulées de clients arrivés depuis Facebook ou Instagram (publicités et publications). Publicité : dépenses réelles de votre compte {ov.account.name}{ov.account.currency !== "XAF" && fx > 0 ? `, converties de ${ov.account.currency} en FCFA` : ""}.</p>
      </div>

      {/* marge du vendeur */}
      {(margin == null || editMargin) ? (
        <div className="bg-card border-2 border-[#FF6800]/50 rounded-2xl p-5 sm:p-6">
          <h3 className="font-bold">Une seule question pour calculer votre bénéfice</h3>
          <p className="text-sm text-muted-foreground mt-1">Quand vous vendez un produit <b>10 000 FCFA</b>, combien vous reste-t-il <b>après avoir payé la marchandise</b> (achat, transport) ? Une moyenne suffit.</p>
          <div className="mt-3 flex flex-wrap items-center gap-2">
            <input inputMode="numeric" value={keep} onChange={(e) => setKeep(e.target.value.replace(/[^\d\s]/g, ""))} placeholder="Ex. 3 000" className="w-40 bg-background border border-border rounded-full px-4 py-2.5 text-sm" />
            <span className="text-sm text-muted-foreground">FCFA sur 10 000</span>
            <button onClick={() => void saveMargin()} className="px-5 py-2.5 rounded-full bg-gradient-primary text-black text-sm font-semibold">Enregistrer</button>
            {editMargin && <button onClick={() => setEditMargin(false)} className="px-4 py-2.5 rounded-full bg-secondary text-sm font-semibold">Annuler</button>}
          </div>
        </div>
      ) : (
        <p className="text-xs text-muted-foreground">Votre marge : il vous reste <b className="text-foreground">{fcfa((margin ?? 0) * 100)}</b> sur 10 000 FCFA vendus, avant commission. <button onClick={() => { setKeep(String(Math.round((margin ?? 0) * 100))); setEditMargin(true); }} className="text-primary hover:underline">Modifier</button></p>
      )}

      {/* repères simples */}
      <div className="grid gap-3 sm:grid-cols-3">
        <div className="rounded-2xl border border-border bg-card p-4">
          <p className="text-xs text-muted-foreground">Pour 1 000 FCFA de publicité, vous avez vendu</p>
          <p className="mt-1 text-xl font-extrabold tabular-nums">{per1000 != null ? fcfa(per1000) : "—"}</p>
          {breakEven && <p className={`mt-1 text-xs ${per1000 != null && per1000 >= breakEven * 1000 ? "text-emerald-500" : "text-muted-foreground"}`}>Il faut au moins {fcfa(breakEven * 1000)} pour gagner de l'argent</p>}
        </div>
        <div className="rounded-2xl border border-border bg-card p-4">
          <p className="text-xs text-muted-foreground">Une commande vous coûte en publicité</p>
          <p className="mt-1 text-xl font-extrabold tabular-nums">{costPerOrder != null ? fcfa(costPerOrder) : "—"}</p>
          {costPerOrder != null && orders > 0 && m != null && <p className="mt-1 text-xs text-muted-foreground">Vous gagnez en moyenne {fcfa((sales / orders) * (m - cRate))} par commande avant publicité</p>}
        </div>
        <div className="rounded-2xl border border-border bg-card p-4">
          <p className="text-xs text-muted-foreground">Commandes venues de Facebook</p>
          <p className="mt-1 text-xl font-extrabold tabular-nums">{n(orders)}</p>
          <p className="mt-1 text-xs text-muted-foreground">{n(am.totals.visitors)} visiteurs · {n(am.totals.carts)} ajouts au panier</p>
        </div>
      </div>

      {/* conseils */}
      {tips.length > 0 && (
        <div className="bg-card border border-border rounded-2xl p-5 sm:p-6">
          <h3 className="font-bold mb-3">Que faire maintenant ?</h3>
          <ul className="space-y-2 text-sm">{tips.slice(0, 4).map((x) => <li key={x} className="flex gap-2"><span className="text-[#FF6800] font-bold">→</span><span>{x}</span></li>)}</ul>
        </div>
      )}

      {/* campagnes en vert / rouge */}
      {byCampaign.length > 0 && (
        <div className="bg-card border border-border rounded-2xl p-5 sm:p-6">
          <h3 className="font-bold mb-1">Campagne par campagne</h3>
          <p className="text-xs text-muted-foreground mb-3">Cliquez sur une campagne pour la voir en détail, la mettre en pause ou changer son budget.</p>
          <div className="space-y-2">
            {byCampaign.map(({ c, cSales, cSpend, cProfit, cOrders }) => {
              const good = cProfit != null ? cProfit > 0 : cSales > cSpend;
              const none = cOrders === 0;
              return (
                <button key={c.id} onClick={() => onOpenCampaign(c)} className="w-full text-left rounded-xl border border-border p-3 hover:border-primary transition flex flex-wrap items-center gap-x-4 gap-y-1">
                  <span className={`px-2 py-0.5 rounded-full text-[11px] font-bold ${none ? "bg-secondary text-muted-foreground" : good ? "bg-emerald-500/15 text-emerald-500" : "bg-red-500/15 text-red-500"}`}>{none ? "Aucune vente" : good ? "Rentable" : "Pas rentable"}</span>
                  <span className="font-semibold flex-1 min-w-[160px] truncate">{c.name}</span>
                  <span className="text-xs text-muted-foreground tabular-nums">Pub {fcfa(cSpend)} · Ventes {fcfa(cSales)} · {cOrders} cmd</span>
                  {cProfit != null && <span className={`text-sm font-bold tabular-nums ${cProfit >= 0 ? "text-emerald-500" : "text-red-500"}`}>{cProfit >= 0 ? "+" : "−"}{fcfa(Math.abs(cProfit))}</span>}
                </button>
              );
            })}
          </div>
        </div>
      )}
    </div>
  );
}
