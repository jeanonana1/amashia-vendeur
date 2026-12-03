import { createFileRoute, Link, useNavigate } from "@tanstack/react-router";
import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { toast } from "sonner";
import { Lock, Search, TrendingUp, Sparkles, ShoppingBag, Eye, Swords, Lightbulb, Bot, Crown, Loader2, Send, Trash2, Info, Plus, SearchX, Store } from "lucide-react";
import { DashboardLayout } from "@/components/seller/dashboard/DashboardLayout";
import { supabase } from "@/integrations/supabase/client";
import { money } from "@/lib/sellerStats";

type Tab = "accueil" | "ventes" | "recherches" | "visites" | "tendances" | "concurrence" | "opportunites" | "boutique" | "ia" | "formule";
type Search = { tab: Tab; days: number; category?: string; city?: string };
const TABS: { id: Tab; label: string; icon: typeof Search }[] = [
  { id: "accueil", label: "Accueil", icon: Sparkles },
  { id: "ventes", label: "Meilleures ventes", icon: ShoppingBag },
  { id: "recherches", label: "Recherches", icon: Search },
  { id: "visites", label: "Visites", icon: Eye },
  { id: "tendances", label: "Tendances", icon: TrendingUp },
  { id: "concurrence", label: "Concurrence", icon: Swords },
  { id: "opportunites", label: "Opportunités", icon: Lightbulb },
  { id: "boutique", label: "Ma boutique", icon: Store },
  { id: "ia", label: "Business AI", icon: Bot },
  { id: "formule", label: "Ma formule", icon: Crown },
];

export const Route = createFileRoute("/dashboard/insights")({
  head: () => ({ meta: [{ title: "Amachia Insights — Amachia Seller" }, { name: "description", content: "Ce que les clients recherchent, ce qui se vend et les opportunités sur Amachia." }] }),
  validateSearch: (s: Record<string, unknown>): Search => ({
    tab: (TABS.some((t) => t.id === s.tab) ? s.tab : "accueil") as Tab,
    days: [7, 30, 90, 365].includes(Number(s.days)) ? Number(s.days) : 30,
    category: typeof s.category === "string" && s.category ? s.category : undefined,
    city: typeof s.city === "string" && ["Douala", "Yaoundé", "autres"].includes(s.city) ? s.city : undefined,
  }),
  component: InsightsPage,
});

type Ctx = { plan: "free" | "pro" | "business"; effective: "free" | "pro" | "business"; beta: boolean; history_days: number; ai: boolean; expires_at: string | null; min_sellers: number; updated_at: string | null };
const growthText = (g: number | null | undefined) => (g == null ? null : g > 0 ? `+${g} %` : `${g} %`);
const when = (iso?: string | null) => (iso ? new Date(iso).toLocaleString("fr-FR", { day: "2-digit", month: "long", hour: "2-digit", minute: "2-digit" }) : "—");

function useRpc<T>(fn: string | null, args: Record<string, unknown>) {
  const [data, setData] = useState<T | null>(null);
  const [error, setError] = useState<string | null>(null);
  const key = JSON.stringify(args);
  useEffect(() => {
    if (!fn) return;
    let alive = true;
    setData(null); setError(null);
    void (supabase as any).rpc(fn, JSON.parse(key)).then(({ data, error }: { data: T; error: { message: string } | null }) => {
      if (!alive) return;
      if (error) setError(error.message); else setData(data);
    });
    return () => { alive = false; };
  }, [fn, key]);
  return { data, error };
}

function InsightsPage() {
  const s = Route.useSearch();
  const navigate = useNavigate({ from: "/dashboard/insights" });
  const set = (patch: Partial<Search>) => void navigate({ search: (p: Search) => ({ ...p, ...patch }), replace: true });
  const { data: ctx } = useRpc<Ctx>("insights_ctx", {});
  const [cats, setCats] = useState<{ slug: string; name: string }[]>([]);
  useEffect(() => { void (supabase as any).from("categories").select("slug, name").order("name").then(({ data }: any) => setCats(data ?? [])); }, []);

  const badge = ctx ? (ctx.beta && ctx.plan === "free" ? "Bêta gratuite" : ctx.plan.toUpperCase()) : "…";
  return (
    <DashboardLayout title="Amachia Insights" subtitle="Ce que les clients recherchent, ce qui se vend vraiment et les nouvelles opportunités sur Amachia.">
      <div className="mb-4 flex flex-wrap items-center gap-2">
        <span className="rounded-full bg-primary/15 px-3 py-1 text-xs font-bold text-primary">{badge}</span>
        {ctx?.updated_at && <span className="text-xs text-muted-foreground">Données mises à jour le {when(ctx.updated_at)}</span>}
      </div>

      <div className="no-scrollbar -mx-4 mb-4 flex gap-1.5 overflow-x-auto px-4 sm:mx-0 sm:flex-wrap sm:px-0">
        {TABS.map((t) => (
          <button key={t.id} onClick={() => set({ tab: t.id })}
            className={`flex shrink-0 items-center gap-1.5 rounded-full px-3.5 py-2 text-sm font-semibold transition ${s.tab === t.id ? "bg-primary text-black" : "bg-secondary text-foreground hover:bg-secondary/70"}`}>
            <t.icon size={15} />{t.label}
          </button>
        ))}
      </div>

      {!["formule", "ia", "boutique"].includes(s.tab) && (
        <div className="mb-5 flex flex-wrap gap-2">
          <select value={s.days} onChange={(e) => set({ days: Number(e.target.value) })} className="h-10 rounded-xl border border-border bg-card px-3 text-sm">
            {[7, 30, 90, 365].map((d) => <option key={d} value={d} disabled={!!ctx && d > ctx.history_days}>{d === 365 ? "12 mois" : `${d} jours`}{ctx && d > ctx.history_days ? " (formule supérieure)" : ""}</option>)}
          </select>
          {s.tab !== "recherches" && (
            <select value={s.category ?? ""} onChange={(e) => set({ category: e.target.value || undefined })} className="h-10 rounded-xl border border-border bg-card px-3 text-sm">
              <option value="">Toutes les catégories</option>
              {cats.map((c) => <option key={c.slug} value={c.slug}>{c.name}</option>)}
            </select>
          )}
          {s.tab !== "concurrence" && (
            <select value={s.city ?? ""} onChange={(e) => set({ city: e.target.value || undefined })} className="h-10 rounded-xl border border-border bg-card px-3 text-sm">
              <option value="">Toutes les villes</option><option value="Douala">Douala</option><option value="Yaoundé">Yaoundé</option><option value="autres">Autres villes</option>
            </select>
          )}
        </div>
      )}

      {s.tab === "accueil" && <Home s={s} go={(t) => set({ tab: t })} />}
      {s.tab === "ventes" && <Sales s={s} />}
      {s.tab === "recherches" && <Searches s={s} />}
      {s.tab === "visites" && <Views s={s} />}
      {s.tab === "tendances" && <Trends s={s} />}
      {s.tab === "concurrence" && <Competition s={s} />}
      {s.tab === "opportunites" && <Opportunities s={s} />}
      {s.tab === "boutique" && <MyShop days={s.days} />}
      {s.tab === "ia" && <BusinessAI ctx={ctx} />}
      {s.tab === "formule" && <Plan />}
    </DashboardLayout>
  );
}

/* ---------------------------------------------------------------- briques d'affichage */
const args = (s: Search) => ({ _days: s.days, _category: s.category ?? null, _city: s.city ?? null });
function Card({ title, icon: Icon, hint, children }: { title: string; icon?: typeof Search; hint?: string; children: ReactNode }) {
  return (
    <section className="rounded-2xl border border-border bg-card p-4 sm:p-5">
      <h3 className="flex items-center gap-2 font-bold">{Icon && <Icon size={17} className="text-primary" />}{title}</h3>
      {hint && <p className="mt-0.5 text-xs text-muted-foreground">{hint}</p>}
      <div className="mt-3">{children}</div>
    </section>
  );
}
function Empty({ children }: { children: ReactNode }) {
  return <p className="flex items-start gap-2 rounded-xl bg-secondary/60 p-3 text-sm text-muted-foreground"><Info size={16} className="mt-0.5 shrink-0" /><span>{children}</span></p>;
}
const notEnough = (n = 3) => `Pas encore assez de données pour cette période. Pour protéger la confidentialité des vendeurs, une statistique n'apparaît que si au moins ${n} vendeurs sont concernés. Elle s'affichera dès que l'activité le permettra.`;
function Skeleton() { return <div className="space-y-2">{[0, 1, 2].map((i) => <div key={i} className="h-10 animate-pulse rounded-xl bg-secondary" />)}</div>; }
function Bar({ value, max }: { value: number; max: number }) {
  return <div className="h-2 w-full overflow-hidden rounded-full bg-secondary"><div className="h-full rounded-full bg-primary" style={{ width: `${Math.max(3, Math.round((100 * value) / Math.max(max, 1)))}%` }} /></div>;
}
function Growth({ g }: { g?: number | null }) {
  if (g == null) return null;
  return <span className={`text-xs font-bold ${g >= 0 ? "text-emerald-500" : "text-red-500"}`}>{growthText(g)}</span>;
}
function Locked({ plan, children }: { plan: "pro" | "business"; children?: ReactNode }) {
  return (
    <div className="relative overflow-hidden rounded-2xl border border-border">
      <div className="pointer-events-none select-none p-5 blur-sm" aria-hidden>{children ?? <Skeleton />}</div>
      <div className="absolute inset-0 grid place-items-center bg-background/60 p-4 text-center">
        <div>
          <Lock className="mx-auto text-primary" />
          <p className="mt-2 font-bold">Disponible avec la formule {plan.toUpperCase()}</p>
          <Link to="/dashboard/insights" search={{ tab: "formule", days: 30 }} className="mt-3 inline-flex rounded-full bg-primary px-4 py-2 text-sm font-bold text-black">Passer à {plan.toUpperCase()}</Link>
        </div>
      </div>
    </div>
  );
}
function AddButton({ name, ref_id }: { name: string; ref_id?: string }) {
  return (
    <Link to="/dashboard/produits/ajouter" search={{ name, ref: ref_id } as never} className="inline-flex items-center gap-1 rounded-full border border-primary/50 px-2.5 py-1 text-xs font-semibold text-primary hover:bg-primary/10">
      <Plus size={13} />Ajouter à ma boutique
    </Link>
  );
}

/* ---------------------------------------------------------------- Accueil : les 3 questions */
function Home({ s, go }: { s: Search; go: (t: Tab) => void }) {
  const { data, error } = useRpc<any>("insights_overview", args(s));
  if (error) return <Empty>{error}</Empty>;
  if (!data) return <Skeleton />;
  return (
    <div className="grid gap-4 lg:grid-cols-3">
      <Card title="Que recherchent les clients ?" icon={Search} hint={`Recherches sur ${data.days} jours`}>
        {data.searched.length === 0 ? <Empty>Pas encore assez de recherches sur cette période. La collecte a démarré : les termes les plus recherchés apparaîtront ici.</Empty> : (
          <ul className="space-y-2">{data.searched.slice(0, 5).map((t: any) => <li key={t.term} className="flex items-center justify-between gap-2 text-sm"><span className="truncate font-medium">{t.term}</span><span className="text-xs text-muted-foreground">{t.searches} recherches</span></li>)}</ul>
        )}
        {data.unmet?.length > 0 && <p className="mt-3 rounded-xl bg-primary/10 p-2.5 text-xs"><b>{data.unmet.length}</b> produit{data.unmet.length > 1 ? "s" : ""} recherché{data.unmet.length > 1 ? "s" : ""} mais introuvable{data.unmet.length > 1 ? "s" : ""} : de belles opportunités.</p>}
        <button onClick={() => go("recherches")} className="mt-3 text-xs font-semibold text-primary">Voir le détail →</button>
      </Card>
      <Card title="Qu'est-ce qui se vend ?" icon={ShoppingBag} hint="Ventes définitives (livrées, non remboursées)">
        {data.sold.categories.length === 0 && data.sold.products.length === 0 ? <Empty>{notEnough()}</Empty> : (
          <ul className="space-y-2">{data.sold.categories.slice(0, 5).map((c: any) => <li key={c.category} className="flex items-center justify-between gap-2 text-sm"><span>{c.name}</span><span className="flex items-center gap-2 text-xs text-muted-foreground">{c.units} ventes <Growth g={c.growth} /></span></li>)}</ul>
        )}
        <button onClick={() => go("ventes")} className="mt-3 text-xs font-semibold text-primary">Voir le détail →</button>
      </Card>
      <Card title="Quelles opportunités ?" icon={Lightbulb} hint="Forte demande et peu de concurrence">
        {data.opportunities_locked ? <Locked plan="pro" /> : !data.opportunities?.length ? <Empty>Pas encore d'opportunité calculable : il faut davantage de recherches et de visites. Revenez dans quelques jours.</Empty> : (
          <ul className="space-y-2.5">{data.opportunities.map((o: any, i: number) => <li key={i} className="text-sm"><b>{o.term ?? o.name}</b><p className="text-xs text-muted-foreground">{o.why}</p></li>)}</ul>
        )}
        <button onClick={() => go("opportunites")} className="mt-3 text-xs font-semibold text-primary">Voir toutes les opportunités →</button>
      </Card>
    </div>
  );
}

/* ---------------------------------------------------------------- A. Meilleures ventes */
function Sales({ s }: { s: Search }) {
  const { data, error } = useRpc<any>("insights_top_sales", args(s));
  if (error) return <Empty>{error}</Empty>;
  if (!data) return <Skeleton />;
  const max = Math.max(1, ...data.categories.map((c: any) => c.units));
  return (
    <div className="grid gap-4 lg:grid-cols-2">
      <Card title="Catégories qui se vendent le plus" icon={ShoppingBag} hint={`Ventes définitives sur ${data.days} jours, toutes boutiques confondues`}>
        {data.categories.length === 0 ? <Empty>{notEnough()}</Empty> : data.categories.map((c: any) => (
          <div key={c.category} className="mb-3">
            <div className="flex items-center justify-between text-sm"><b>{c.name}</b><span className="flex items-center gap-2">{c.units} ventes · {money(c.revenue)} <Growth g={c.growth} /></span></div>
            <Bar value={c.units} max={max} />
            {c.growth != null && <p className="mt-0.5 text-xs text-muted-foreground">Les ventes de cette catégorie ont {c.growth >= 0 ? "augmenté" : "baissé"} de {Math.abs(c.growth)} % par rapport à la période précédente.</p>}
          </div>
        ))}
      </Card>
      <Card title="Produits les plus vendus" icon={TrendingUp} hint={data.limited ? "Aperçu : 10 premiers produits (formule FREE)" : "Quantités en fourchettes, pour protéger les vendeurs"}>
        {data.products.length === 0 ? <Empty>{notEnough()}</Empty> : data.products.map((p: any) => (
          <div key={p.ref_id} className="mb-2.5 flex items-center gap-3">
            {p.image ? <img src={p.image} alt="" loading="lazy" className="h-12 w-12 shrink-0 rounded-lg object-cover" /> : <div className="h-12 w-12 shrink-0 rounded-lg bg-secondary" />}
            <div className="min-w-0 flex-1"><p className="line-clamp-1 text-sm font-medium">{p.title}</p><p className="text-xs text-muted-foreground">{p.units_range} ventes <Growth g={p.growth} /></p></div>
            <AddButton name={p.title} ref_id={p.ref_id} />
          </div>
        ))}
      </Card>
    </div>
  );
}

/* ---------------------------------------------------------------- B. Recherches */
function Searches({ s }: { s: Search }) {
  const { data, error } = useRpc<any>("insights_searches", args(s));
  if (error) return <Empty>{error}</Empty>;
  if (!data) return <Skeleton />;
  const max = Math.max(1, ...data.top.map((t: any) => t.searches));
  return (
    <div className="grid gap-4 lg:grid-cols-2">
      <Card title="Recherchés mais introuvables" icon={SearchX} hint="Les clients les cherchent, mais aucun ou très peu de produits leur correspondent : vos meilleures opportunités.">
        {data.unmet == null ? <Locked plan="pro" /> : data.unmet.length === 0 ? <Empty>Aucune recherche introuvable pour cette période (ou pas encore assez de recherches).</Empty> : data.unmet.map((t: any) => (
          <div key={t.term} className="mb-2 flex items-center justify-between gap-2 rounded-xl bg-primary/5 p-2.5 text-sm">
            <div><b>{t.term}</b><p className="text-xs text-muted-foreground">{t.searches} recherches, dont {t.zero} sans aucun résultat</p></div>
            <AddButton name={t.term} />
          </div>
        ))}
      </Card>
      <Card title="Termes les plus recherchés" icon={Search} hint={data.limited ? "Aperçu : 5 premiers termes (formule FREE)" : `Sur ${data.days} jours`}>
        {data.top.length === 0 ? <Empty>Pas encore assez de recherches sur cette période. La collecte a démarré : les termes apparaîtront au fil des jours.</Empty> : data.top.map((t: any) => (
          <div key={t.term} className="mb-2.5">
            <div className="flex items-center justify-between text-sm"><b>{t.term}</b><span className="flex items-center gap-2 text-xs">{t.searches} recherches <Growth g={t.growth} /></span></div>
            <Bar value={t.searches} max={max} />
            {t.found_rate != null && <p className="mt-0.5 text-xs text-muted-foreground">{t.found_rate} % des recherches trouvent au moins un produit.</p>}
          </div>
        ))}
      </Card>
    </div>
  );
}

/* ---------------------------------------------------------------- C. Visites */
function Views({ s }: { s: Search }) {
  const { data, error } = useRpc<any>("insights_views", args(s));
  if (error) return <Empty>{error}</Empty>;
  if (!data) return <Skeleton />;
  if (data.locked) return <Locked plan="pro" />;
  const max = Math.max(1, ...data.categories.map((c: any) => c.views));
  return (
    <div className="grid gap-4 lg:grid-cols-2">
      <Card title="Catégories les plus consultées" icon={Eye} hint="Visites réelles (hors robots et hors vendeurs sur leurs propres produits)">
        {data.categories.length === 0 ? <Empty>{notEnough()}</Empty> : data.categories.map((c: any) => (
          <div key={c.category} className="mb-2.5">
            <div className="flex items-center justify-between text-sm"><b>{c.name}</b><span className="flex items-center gap-2 text-xs">{c.views} visites <Growth g={c.growth} /></span></div>
            <Bar value={c.views} max={max} />
            {c.conversion != null && <p className="mt-0.5 text-xs text-muted-foreground">Taux de conversion : {c.conversion} % (ventes ÷ visites).</p>}
          </div>
        ))}
      </Card>
      <Card title="Produits les plus consultés" icon={TrendingUp} hint="Visites en fourchettes">
        {data.products.length === 0 ? <Empty>{notEnough()}</Empty> : data.products.map((p: any) => (
          <div key={p.ref_id} className="mb-2 flex items-center justify-between gap-2 text-sm"><span className="line-clamp-1">{p.title}</span><span className="shrink-0 text-xs">{p.views_range} <Growth g={p.growth} /></span></div>
        ))}
      </Card>
    </div>
  );
}

/* ---------------------------------------------------------------- D. Tendances */
function Trends({ s }: { s: Search }) {
  const { data, error } = useRpc<any>("insights_trends", args(s));
  if (error) return <Empty>{error}</Empty>;
  if (!data) return <Skeleton />;
  const none = <Empty>Pas encore de tendance fiable : une tendance n'est calculée qu'au-delà d'un volume minimum, pour éviter les faux signaux. Elle apparaîtra quand l'activité le permettra.</Empty>;
  return (
    <div className="grid gap-4 lg:grid-cols-2">
      <Card title="Recherches en forte hausse" icon={TrendingUp} hint={`${data.days} derniers jours comparés aux ${data.days} jours précédents${data.limited ? " · aperçu FREE" : ""}`}>
        {data.terms.length === 0 ? none : data.terms.map((t: any) => <p key={t.term} className="mb-2 text-sm"><b>{t.term}</b> : {t.previous} → {t.current} recherches (<Growth g={t.growth} />)</p>)}
      </Card>
      <Card title="Catégories en progression" icon={Sparkles} hint="Évolution des visites">
        {data.categories.length === 0 ? none : data.categories.map((c: any) => <p key={c.category} className="mb-2 text-sm">L'intérêt pour <b>{c.name}</b> a augmenté de <Growth g={c.growth} /> sur la période.</p>)}
      </Card>
    </div>
  );
}

/* ---------------------------------------------------------------- E. Concurrence */
const LEVEL: Record<string, string> = { faible: "bg-emerald-500/15 text-emerald-500", moyen: "bg-amber-500/15 text-amber-500", "élevé": "bg-red-500/15 text-red-500" };
function Competition({ s }: { s: Search }) {
  const { data, error } = useRpc<any>("insights_competition", { _category: s.category ?? null });
  if (error) return <Empty>{error}</Empty>;
  if (!data) return <Skeleton />;
  if (data.locked) return <Locked plan="pro" />;
  return (
    <div className="grid gap-4 lg:grid-cols-2">
      <Card title="Concurrence par catégorie" icon={Swords} hint="Nombre de boutiques et d'offres en ligne aujourd'hui. Les catégories à faible concurrence sont en tête.">
        {data.categories.length === 0 ? <Empty>Aucune offre en ligne dans cette catégorie.</Empty> : data.categories.map((c: any) => (
          <div key={c.category} className="mb-2.5 rounded-xl border border-border p-3 text-sm">
            <div className="flex items-center justify-between gap-2"><b>{c.name}</b><span className={`rounded-full px-2.5 py-0.5 text-xs font-semibold ${LEVEL[c.level]}`}>Concurrence {c.level}</span></div>
            <p className="mt-1 text-xs text-muted-foreground">{c.sellers} boutique{c.sellers > 1 ? "s" : ""} · {c.offers} offre{c.offers > 1 ? "s" : ""}{c.price ? ` · prix de ${money(c.price.min)} à ${money(c.price.max)} (médiane ${money(c.price.median)})` : ""}</p>
          </div>
        ))}
      </Card>
      <Card title="Produits proposés par plusieurs boutiques" icon={Store} hint="Même produit de référence">
        {data.products.length === 0 ? <Empty>Aucun produit n'est encore proposé par plusieurs boutiques.</Empty> : data.products.map((p: any) => (
          <p key={p.ref_id} className="mb-2 text-sm"><b className="line-clamp-1">{p.title}</b><span className="text-xs text-muted-foreground">{p.sellers} boutiques{p.price ? ` · ${money(p.price.min)} à ${money(p.price.max)}` : ""}</span></p>
        ))}
      </Card>
    </div>
  );
}

/* ---------------------------------------------------------------- F. Opportunités */
function Opportunities({ s }: { s: Search }) {
  const { data, error } = useRpc<any>("insights_opportunities", args(s));
  if (error) return <Empty>{error}</Empty>;
  if (!data) return <Skeleton />;
  if (data.locked) return <Locked plan="pro" />;
  return (
    <Card title="Opportunités commerciales" icon={Lightbulb} hint="Indicateur calculé à partir des recherches, visites, ventes, de l'évolution de la demande et de la concurrence (score sur 100). C'est une aide à la décision, pas une garantie de ventes.">
      {data.items.length === 0 ? <Empty>Pas encore d'opportunité calculable : il faut davantage de recherches et de visites sur cette période. Revenez dans quelques jours.</Empty> : (
        <div className="grid gap-3 md:grid-cols-2">
          {data.items.map((o: any, i: number) => (
            <div key={i} className="rounded-xl border border-border p-3">
              <div className="flex items-start justify-between gap-2">
                <div><p className="font-bold">{o.term ?? o.name}</p><p className="text-xs text-muted-foreground">{o.kind === "search" ? "Recherche des clients" : "Catégorie"} · concurrence {o.competition}</p></div>
                <span className="rounded-full bg-primary/15 px-2.5 py-1 text-xs font-extrabold text-primary">{o.score}/100</span>
              </div>
              <p className="mt-2 text-sm">{o.why}.</p>
              <div className="mt-2"><AddButton name={o.term ?? o.name} /></div>
            </div>
          ))}
        </div>
      )}
    </Card>
  );
}

/* ---------------------------------------------------------------- Ma boutique (gratuit) */
function MyShop({ days }: { days: number }) {
  const { data, error } = useRpc<any>("insights_my_shop", { _days: days });
  if (error) return <Empty>{error}</Empty>;
  if (!data) return <Skeleton />;
  const conv = data.views > 0 ? Math.round((1000 * data.sales.units) / data.views) / 10 : null;
  return (
    <div className="space-y-4">
      <div className="grid gap-3 sm:grid-cols-4">
        {[["Ventes définitives", data.sales.units], ["Chiffre d'affaires", money(data.sales.revenue)], ["Visites", data.views], ["Conversion", conv == null ? "—" : `${conv} %`]].map(([l, v]) => (
          <div key={String(l)} className="rounded-2xl border border-border bg-card p-4"><p className="text-xs text-muted-foreground">{l}</p><p className="mt-1 text-xl font-extrabold">{v}</p></div>
        ))}
      </div>
      <Card title="Position de vos prix" icon={Store} hint="Comparée aux autres boutiques du même rayon (au moins 3 boutiques)">
        {data.products.length === 0 ? <Empty>Vous n'avez pas encore de produit en ligne.</Empty> : data.products.map((p: any, i: number) => (
          <div key={i} className="mb-2 flex items-center justify-between gap-2 text-sm"><span className="line-clamp-1">{p.title}</span><span className="shrink-0 text-xs text-muted-foreground">{money(p.price)} · {p.position ?? "pas assez de boutiques pour comparer"}</span></div>
        ))}
      </Card>
    </div>
  );
}

/* ---------------------------------------------------------------- Business AI */
type Msg = { role: "user" | "assistant"; content: string; data?: { tool: string; result: any }[] };
const EXAMPLES = ["Quels produits devrais-je vendre actuellement ?", "Quels produits ont une forte demande et peu de concurrence ?", "Comment évolue la demande dans ma catégorie ?", "Quels nouveaux produits pourrais-je ajouter à mon catalogue ?"];
const TOOL_LABEL: Record<string, string> = { get_top_sales: "Meilleures ventes", get_searches: "Recherches", get_unmet_searches: "Recherches introuvables", get_views: "Visites", get_trending: "Tendances", get_competition: "Concurrence", get_opportunities: "Opportunités", get_my_shop_stats: "Ma boutique" };

function BusinessAI({ ctx }: { ctx: Ctx | null }) {
  const [msgs, setMsgs] = useState<Msg[]>([]);
  const [q, setQ] = useState("");
  const [busy, setBusy] = useState(false);
  const [conv, setConv] = useState<string | null>(null);
  const [usage, setUsage] = useState<{ used: number; quota: number } | null>(null);
  const end = useRef<HTMLDivElement>(null);
  const loadHistory = useCallback(async () => {
    const { data } = await (supabase as any).from("insights_ai_messages").select("role, content, data, conversation_id, created_at").order("created_at", { ascending: false }).limit(20);
    const rows = (data ?? []).reverse();
    if (rows.length) setConv(rows[rows.length - 1].conversation_id);
    setMsgs(rows.map((r: any) => ({ role: r.role, content: r.content, data: r.data ?? undefined })));
    const { data: plan } = await (supabase as any).rpc("insights_my_plan");
    if (plan?.ai) setUsage({ used: plan.ai.used, quota: plan.ai.quota });
  }, []);
  useEffect(() => { if (ctx?.ai) void loadHistory(); }, [ctx?.ai, loadHistory]);
  useEffect(() => { end.current?.scrollIntoView({ behavior: "smooth" }); }, [msgs.length]);
  if (!ctx) return <Skeleton />;
  if (!ctx.ai) return (
    <Locked plan="business">
      <p className="font-bold">Amachia Business AI</p>
      {EXAMPLES.map((e) => <p key={e} className="mt-2 rounded-xl bg-secondary p-3 text-sm">{e}</p>)}
    </Locked>
  );
  async function ask(text: string) {
    const question = text.trim();
    if (question.length < 3 || busy) return;
    setQ(""); setBusy(true);
    setMsgs((m) => [...m, { role: "user", content: question }]);
    const { data, error } = await supabase.functions.invoke("insights-ai", { body: { question, conversation_id: conv } });
    setBusy(false);
    if (error) { setMsgs((m) => [...m, { role: "assistant", content: "Business AI est momentanément indisponible. Le reste d'Insights fonctionne normalement." }]); return; }
    if (data?.blocked || data?.unavailable) { setMsgs((m) => [...m, { role: "assistant", content: data.message }]); return; }
    setConv(data.conversation_id);
    setUsage({ used: data.used, quota: data.quota });
    setMsgs((m) => [...m, { role: "assistant", content: data.answer, data: data.data }]);
  }
  async function clear() {
    await (supabase as any).rpc("insights_ai_clear", { _conversation: null });
    setMsgs([]); setConv(null); toast.success("Historique effacé.");
  }
  return (
    <div className="rounded-2xl border border-border bg-card">
      <div className="flex flex-wrap items-center justify-between gap-2 border-b border-border p-4">
        <p className="flex items-center gap-2 font-bold"><Bot size={18} className="text-primary" />Amachia Business AI</p>
        <div className="flex items-center gap-3 text-xs text-muted-foreground">
          {usage && <span>{usage.used} / {usage.quota} questions ce mois-ci</span>}
          {msgs.length > 0 && <button onClick={() => void clear()} className="inline-flex items-center gap-1 hover:text-red-500"><Trash2 size={13} />Effacer</button>}
        </div>
      </div>
      <div className="max-h-[60vh] min-h-[280px] space-y-3 overflow-y-auto p-4">
        {msgs.length === 0 && (
          <div>
            <p className="text-sm text-muted-foreground">Posez une question sur le marché Amachia. Les réponses s'appuient uniquement sur les données réelles d'Insights, avec la période et la date de mise à jour.</p>
            <div className="mt-3 grid gap-2 sm:grid-cols-2">{EXAMPLES.map((e) => <button key={e} onClick={() => void ask(e)} className="rounded-xl border border-border p-3 text-left text-sm hover:border-primary">{e}</button>)}</div>
          </div>
        )}
        {msgs.map((m, i) => (
          <div key={i} className={m.role === "user" ? "ml-auto max-w-[85%] rounded-2xl bg-primary px-4 py-2.5 text-sm text-black" : "max-w-[95%]"}>
            {m.role === "user" ? m.content : (
              <div className="rounded-2xl bg-secondary/60 px-4 py-3 text-sm">
                <div className="whitespace-pre-wrap">{m.content.replace(/\*\*/g, "")}</div>
                {m.data && m.data.length > 0 && (
                  <details className="mt-2 text-xs"><summary className="cursor-pointer font-semibold text-primary">Chiffres utilisés ({m.data.map((d) => TOOL_LABEL[d.tool] ?? d.tool).join(", ")})</summary>
                    {m.data.map((d, k) => <pre key={k} className="mt-1 max-h-48 overflow-auto rounded-lg bg-background p-2 text-[11px]">{JSON.stringify(d.result, (key, v) => (key === "ctx" ? undefined : v), 1)}</pre>)}
                  </details>
                )}
              </div>
            )}
          </div>
        ))}
        {busy && <p className="flex items-center gap-2 text-sm text-muted-foreground"><Loader2 size={15} className="animate-spin" />Analyse des données…</p>}
        <div ref={end} />
      </div>
      <form onSubmit={(e) => { e.preventDefault(); void ask(q); }} className="flex gap-2 border-t border-border p-3">
        <input value={q} onChange={(e) => setQ(e.target.value)} maxLength={1000} placeholder="Votre question…" className="h-11 flex-1 rounded-xl border border-border bg-background px-3 text-sm" />
        <button disabled={busy || q.trim().length < 3} className="grid h-11 w-11 place-items-center rounded-xl bg-primary text-black disabled:opacity-50" aria-label="Envoyer"><Send size={17} /></button>
      </form>
    </div>
  );
}

/* ---------------------------------------------------------------- Ma formule */
function Plan() {
  const { data, error } = useRpc<any>("insights_my_plan", {});
  if (error) return <Empty>{error}</Empty>;
  if (!data) return <Skeleton />;
  const ctx: Ctx = data.ctx;
  return (
    <div className="space-y-4">
      {ctx.beta && <p className="rounded-2xl bg-primary/10 p-4 text-sm"><b>Insights est en version Bêta.</b> Toutes les statistiques sont accessibles gratuitement pendant cette période, sauf Amachia Business AI (formule BUSINESS).</p>}
      <div className="grid gap-3 md:grid-cols-3">
        {data.plans.map((p: any) => (
          <div key={p.code} className={`rounded-2xl border p-5 ${ctx.plan === p.code ? "border-primary bg-primary/5" : "border-border bg-card"}`}>
            <p className="text-lg font-extrabold">{p.name}</p>
            <p className="mt-1 text-2xl font-extrabold">{p.price_fcfa === 0 ? "Gratuit" : `${p.price_fcfa.toLocaleString("fr-FR")} FCFA`}<span className="text-sm font-normal text-muted-foreground">{p.price_fcfa ? " / mois" : ""}</span></p>
            <p className="mt-2 text-sm text-muted-foreground">{p.description}</p>
            <p className="mt-2 text-xs text-muted-foreground">Historique : {p.history_days ? `${p.history_days} jours` : "complet"}</p>
            {ctx.plan === p.code && <p className="mt-3 text-sm font-bold text-primary">Votre formule{ctx.expires_at ? ` jusqu'au ${new Date(ctx.expires_at).toLocaleDateString("fr-FR")}` : ""}</p>}
          </div>
        ))}
      </div>
      <div className="rounded-2xl border border-border bg-card p-4 text-sm">
        <p className="font-bold">Souscrire ou renouveler</p>
        <p className="mt-1 text-muted-foreground">Le paiement en ligne n'est pas encore disponible. Envoyez votre demande au service Amachia (Paramètres → Support) en précisant la formule souhaitée : elle est activée dès réception du paiement Mobile Money, et vous recevez une notification. À l'échéance, vous repassez automatiquement à FREE ; un rappel vous est envoyé 3 jours avant.</p>
        <Link to="/dashboard/parametres" className="mt-3 inline-flex rounded-full bg-primary px-4 py-2 text-sm font-bold text-black">Contacter Amachia</Link>
      </div>
      <div className="rounded-2xl border border-border bg-card p-4 text-sm">
        <p className="mb-2 font-bold">Historique de mes abonnements</p>
        {data.history.length === 0 ? <p className="text-muted-foreground">Aucun abonnement pour le moment.</p> : data.history.map((h: any, i: number) => (
          <p key={i} className="flex flex-wrap justify-between gap-2 border-b border-border py-1.5 last:border-0"><span>{h.plan.toUpperCase()} · du {new Date(h.starts_at).toLocaleDateString("fr-FR")} au {new Date(h.expires_at).toLocaleDateString("fr-FR")}</span><span className="text-muted-foreground">{money(h.amount)} · {h.status === "active" ? "active" : h.status === "expired" ? "terminée" : h.status === "refunded" ? "remboursée" : "annulée"}</span></p>
        ))}
      </div>
    </div>
  );
}
