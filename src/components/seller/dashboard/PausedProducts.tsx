import { useCallback, useEffect, useState } from "react";
import { Link } from "@tanstack/react-router";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";

/**
 * Produits retirés de la marketplace (rupture de stock ou 45 jours sans vente) et produits bientôt retirés.
 * Boutons « Remettre en stock » et « Republier » : le produit repart en ligne pour une nouvelle période de 45 jours.
 */
type Paused = { id: string; name: string; image: string | null; reason: "rupture" | "inactif"; paused_at: string; stock: number | null };
type Soon = { id: string; name: string; days_left: number };
type Data = { paused: Paused[]; soon: Soon[] };
const rpc = (fn: string, args?: Record<string, unknown>) => (supabase as unknown as { rpc: (f: string, a?: unknown) => Promise<{ data: unknown; error: { message: string } | null }> }).rpc(fn, args);
const clean = (m: string) => m.replace(/^.*?:\s(?=[A-ZÀ-Ü])/, "");

export function PausedProducts({ compact = false }: { compact?: boolean }) {
  const [d, setD] = useState<Data | null>(null);
  const [qty, setQty] = useState<Record<string, string>>({});
  const [busy, setBusy] = useState<string | null>(null);
  const load = useCallback(async () => { const { data } = await rpc("seller_paused_products"); setD((data as Data) ?? { paused: [], soon: [] }); }, []);
  useEffect(() => { void load(); }, [load]);
  if (!d || (!d.paused.length && !d.soon.length)) return null;
  const republish = async (p: { id: string }, stock?: number) => {
    setBusy(p.id);
    const { error } = await rpc("seller_product_republish", { _id: p.id, _stock: stock ?? null });
    setBusy(null);
    if (error) { toast.error(clean(error.message)); return; }
    toast.success("Produit remis en ligne pour 45 jours."); void load();
  };
  return (
    <div className="mb-6 space-y-3">
      {d.paused.length > 0 && (
        <div className="rounded-2xl border border-amber-300 bg-amber-50 p-4 text-amber-950 dark:border-amber-500/40 dark:bg-amber-500/10 dark:text-amber-100">
          <p className="font-bold">⚠️ {d.paused.length} produit{d.paused.length > 1 ? "s" : ""} retiré{d.paused.length > 1 ? "s" : ""} de la marketplace</p>
          <p className="mt-0.5 text-xs opacity-80">Les clients ne voient que les produits en stock et vendus récemment : remettez-les en ligne en un clic.</p>
          <ul className="mt-3 space-y-2">
            {(compact ? d.paused.slice(0, 3) : d.paused).map((p) => (
              <li key={p.id} className="flex flex-wrap items-center gap-3 rounded-xl bg-white/80 p-2.5 dark:bg-black/20">
                {p.image ? <img src={p.image} alt="" className="h-11 w-11 rounded-lg object-cover" /> : <span className="h-11 w-11 rounded-lg bg-black/10" />}
                <span className="min-w-0 flex-1">
                  <b className="line-clamp-1 text-sm">{p.name}</b>
                  <span className="text-xs opacity-80">{p.reason === "rupture" ? "Rupture de stock" : "45 jours sans vente"} · retiré le {new Date(p.paused_at).toLocaleDateString("fr-FR")}</span>
                </span>
                {p.reason === "rupture" ? (
                  <span className="flex items-center gap-2">
                    <input inputMode="numeric" value={qty[p.id] ?? ""} onChange={(e) => setQty((q) => ({ ...q, [p.id]: e.target.value.replace(/\D/g, "").slice(0, 5) }))} placeholder="Qté" className="h-9 w-16 rounded-lg border border-border bg-background px-2 text-sm" />
                    <button disabled={busy === p.id || !Number(qty[p.id])} onClick={() => void republish(p, Number(qty[p.id]))} className="h-9 rounded-full bg-primary px-3 text-xs font-bold text-primary-foreground disabled:opacity-50">Remettre en stock</button>
                  </span>
                ) : (
                  <button disabled={busy === p.id} onClick={() => void republish(p)} className="h-9 rounded-full bg-primary px-3 text-xs font-bold text-primary-foreground disabled:opacity-50">Republier</button>
                )}
              </li>
            ))}
          </ul>
          {compact && d.paused.length > 3 && <Link to="/dashboard/produits" className="mt-2 inline-block text-xs font-semibold underline">Voir les {d.paused.length} produits retirés</Link>}
        </div>
      )}
      {d.soon.length > 0 && (
        <div className="rounded-2xl border border-border bg-card p-4">
          <p className="text-sm font-bold">⏳ Bientôt retirés faute de vente</p>
          <p className="text-xs text-muted-foreground">Un produit sans aucune vente pendant 45 jours est retiré automatiquement. Baissez le prix, améliorez les photos ou lancez une promotion.</p>
          <ul className="mt-2 divide-y divide-border text-sm">
            {d.soon.map((s) => <li key={s.id} className="flex justify-between gap-3 py-1.5"><span className="truncate">{s.name}</span><span className="shrink-0 font-semibold text-amber-600">{s.days_left} jour{s.days_left > 1 ? "s" : ""}</span></li>)}
          </ul>
        </div>
      )}
    </div>
  );
}
