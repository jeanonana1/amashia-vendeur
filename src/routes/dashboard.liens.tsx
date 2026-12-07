import { createFileRoute } from "@tanstack/react-router";
import { useEffect, useMemo, useState } from "react";
import { toast } from "sonner";
import { Copy, Check, Loader2, MessageCircle, Plus, ExternalLink } from "lucide-react";
import { DashboardLayout } from "@/components/seller/dashboard/DashboardLayout";
import { supabase } from "@/integrations/supabase/client";
import { shortUrl } from "@/lib/urls";

export const Route = createFileRoute("/dashboard/liens")({
  head: () => ({ meta: [{ title: "Liens de partage — Amachia Seller" }] }),
  component: LinksPage,
});

type Row = { code: string; target_type: "product" | "shop"; target_id: string; source: string; label: string | null; title: string | null; ref_no: number | null; is_active: boolean; created_at: string; total: number; d7: number; d30: number };
type Item = { type: "product" | "shop"; id: string; title: string };
const db = supabase as unknown as { rpc: (f: string, a?: unknown) => PromiseLike<{ data: unknown; error: { message: string } | null }> };
const nf = (n: number) => n.toLocaleString("fr-FR");

/**
 * Liens courts du vendeur : un lien pour sa boutique et pour chacun de ses produits, prêts à copier ou à
 * envoyer sur WhatsApp, avec le nombre de clics (robots exclus) sur 7 jours, 30 jours et au total.
 * Liens de campagne nommés (ex. « Statut WhatsApp de Noël ») pour savoir quelle publication rapporte.
 */
function LinksPage() {
  const [rows, setRows] = useState<Row[] | null>(null);
  const [items, setItems] = useState<Item[]>([]);
  const [busy, setBusy] = useState(false);
  const [copied, setCopied] = useState<string | null>(null);
  const [camp, setCamp] = useState({ target: "", name: "" });

  async function load() {
    const { data, error } = await db.rpc("seller_short_links");
    if (error) { toast.error(error.message); setRows([]); return; }
    setRows((data as Row[]) ?? []);
  }

  useEffect(() => {
    void (async () => {
      const { data: { user } } = await supabase.auth.getUser();
      if (!user) return;
      const { data: s } = await (supabase as any).from("sellers").select("id, name").eq("owner_id", user.id).maybeSingle();
      if (!s) { setRows([]); return; }
      const { data: prods } = await (supabase as any).from("products").select("id, title").eq("seller_id", s.id).eq("is_published", true).order("created_at", { ascending: false }).limit(200);
      const list: Item[] = [{ type: "shop", id: s.id, title: s.name }, ...((prods ?? []) as { id: string; title: string }[]).map((p) => ({ type: "product" as const, id: p.id, title: p.title }))];
      setItems(list);
      // un lien « tableau de bord » par produit et pour la boutique (créé une fois, réutilisé ensuite)
      await Promise.all(list.map((it) => db.rpc("short_link_get", { _target_type: it.type, _target_id: it.id, _source: "vendor_dashboard" })));
      await load();
    })();
  }, []);

  const main = useMemo(() => (rows ?? []).filter((r) => r.source === "vendor_dashboard"), [rows]);
  const others = useMemo(() => (rows ?? []).filter((r) => r.source !== "vendor_dashboard"), [rows]);
  const totals = useMemo(() => (rows ?? []).reduce((a, r) => ({ d7: a.d7 + r.d7, d30: a.d30 + r.d30, total: a.total + r.total }), { d7: 0, d30: 0, total: 0 }), [rows]);

  const copy = async (code: string) => {
    try { await navigator.clipboard.writeText(shortUrl(code)); setCopied(code); toast.success("Lien copié"); window.setTimeout(() => setCopied(null), 1500); }
    catch { toast.error("Copie impossible"); }
  };
  const wa = (r: Row) => `https://wa.me/?text=${encodeURIComponent(`${r.title ?? "Ma boutique"} sur Amachia\n${shortUrl(r.code)}`)}`;

  async function createCampaign() {
    const name = camp.name.trim();
    const it = items.find((x) => `${x.type}:${x.id}` === camp.target);
    if (!it || name.length < 2) return toast.error("Choisissez un produit (ou la boutique) et donnez un nom à la campagne.");
    const src = `campaign:${name.toLowerCase().normalize("NFD").replace(/[̀-ͯ]/g, "").replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 40)}`;
    setBusy(true);
    const { error } = await db.rpc("short_link_get", { _target_type: it.type, _target_id: it.id, _source: src, _label: name });
    setBusy(false);
    if (error) return toast.error(error.message);
    toast.success("Lien de campagne créé");
    setCamp({ target: "", name: "" });
    void load();
  }

  return (
    <DashboardLayout title="Liens de partage" subtitle="Des liens courts pour partager votre boutique et vos produits, et voir combien de personnes cliquent.">
      <div className="space-y-6">
        <div className="grid grid-cols-3 gap-3">
          {[["7 derniers jours", totals.d7], ["30 derniers jours", totals.d30], ["Total", totals.total]].map(([l, v]) => (
            <div key={l as string} className="rounded-2xl border border-border bg-card p-4">
              <p className="text-xs text-muted-foreground">{l}</p>
              <p className="mt-1 text-2xl font-extrabold tabular-nums">{nf(v as number)}</p>
              <p className="text-[11px] text-muted-foreground">clics (hors robots)</p>
            </div>
          ))}
        </div>

        <section className="rounded-2xl border border-border bg-card p-4 sm:p-5">
          <h2 className="font-bold">Créer un lien de campagne</h2>
          <p className="mt-1 text-sm text-muted-foreground">Un lien différent par publication (statut WhatsApp, page Facebook, groupe…) pour savoir laquelle vous apporte le plus de visites.</p>
          <div className="mt-3 grid gap-3 sm:grid-cols-[1fr_1fr_auto]">
            <select value={camp.target} onChange={(e) => setCamp({ ...camp, target: e.target.value })} className="w-full rounded-xl border border-border bg-background px-3 py-3 text-sm">
              <option value="">Produit ou boutique…</option>
              {items.map((it) => <option key={`${it.type}:${it.id}`} value={`${it.type}:${it.id}`}>{it.type === "shop" ? `Boutique — ${it.title}` : it.title}</option>)}
            </select>
            <input value={camp.name} onChange={(e) => setCamp({ ...camp, name: e.target.value })} maxLength={60} placeholder="Nom de la campagne (ex. Statut Noël)" className="w-full rounded-xl border border-border bg-background px-3 py-3 text-sm" />
            <button type="button" onClick={() => void createCampaign()} disabled={busy} className="inline-flex items-center justify-center gap-2 rounded-full bg-primary px-5 py-3 text-sm font-bold text-black disabled:opacity-50">
              {busy ? <Loader2 size={15} className="animate-spin" /> : <Plus size={15} />} Créer
            </button>
          </div>
        </section>

        {rows === null ? (
          <p className="flex items-center gap-2 text-sm text-muted-foreground"><Loader2 size={15} className="animate-spin" /> Préparation de vos liens…</p>
        ) : (
          <>
            <LinkTable title="Boutique et produits" rows={main} copied={copied} onCopy={copy} wa={wa} />
            {others.length > 0 && <LinkTable title="Campagnes et partages des clients" rows={others} copied={copied} onCopy={copy} wa={wa} showSource />}
          </>
        )}
      </div>
    </DashboardLayout>
  );
}

function LinkTable({ title, rows, copied, onCopy, wa, showSource }: { title: string; rows: Row[]; copied: string | null; onCopy: (c: string) => void; wa: (r: Row) => string; showSource?: boolean }) {
  const src = (s: string) => s.startsWith("campaign:") ? "Campagne" : ({ whatsapp: "WhatsApp", facebook: "Facebook", x: "X", telegram: "Telegram", email: "E-mail", copy: "Lien copié", native: "Partage du téléphone" } as Record<string, string>)[s] ?? s;
  return (
    <section className="rounded-2xl border border-border bg-card">
      <h2 className="border-b border-border px-4 py-3 font-bold sm:px-5">{title}</h2>
      <div className="overflow-x-auto p-3 sm:p-4">
        {rows.length === 0 ? <p className="px-2 py-3 text-sm text-muted-foreground">Aucun lien pour le moment.</p> : (
        <table className="w-full min-w-[760px] text-sm">
          <thead><tr className="text-left text-[11px] uppercase tracking-wider text-muted-foreground"><th className="py-2">Page</th>{showSource && <th className="py-2">Source</th>}<th className="py-2">Lien court</th><th className="py-2 text-right">7 jours</th><th className="py-2 text-right">30 jours</th><th className="py-2 text-right">Total</th><th className="py-2 text-center">Partager</th></tr></thead>
          <tbody>
            {rows.map((r) => (
              <tr key={r.code}>
                <td className="py-2.5 font-semibold">{r.target_type === "shop" ? `Boutique — ${r.title ?? ""}` : r.title}</td>
                {showSource && <td className="py-2.5 text-xs">{r.label ?? src(r.source)}</td>}
                <td className="py-2.5 font-mono text-xs text-primary">{shortUrl(r.code).replace(/^https?:\/\//, "")}</td>
                <td className="py-2.5 text-right tabular-nums">{nf(r.d7)}</td>
                <td className="py-2.5 text-right tabular-nums">{nf(r.d30)}</td>
                <td className="py-2.5 text-right font-bold tabular-nums">{nf(r.total)}</td>
                <td className="py-2.5">
                  <div className="flex justify-center gap-1.5">
                    <button type="button" onClick={() => onCopy(r.code)} className="inline-flex items-center gap-1 rounded-full border border-border px-3 py-1.5 text-xs font-semibold hover:bg-secondary">{copied === r.code ? <Check size={13} className="text-emerald-500" /> : <Copy size={13} />} Copier</button>
                    <a href={wa(r)} target="_blank" rel="noreferrer" className="inline-flex items-center gap-1 rounded-full bg-emerald-600 px-3 py-1.5 text-xs font-semibold text-white"><MessageCircle size={13} /> WhatsApp</a>
                    <a href={shortUrl(r.code)} target="_blank" rel="noreferrer" aria-label="Ouvrir" className="grid h-7 w-7 place-items-center rounded-full border border-border hover:bg-secondary"><ExternalLink size={13} /></a>
                  </div>
                </td>
              </tr>
            ))}
          </tbody>
        </table>)}
      </div>
    </section>
  );
}
