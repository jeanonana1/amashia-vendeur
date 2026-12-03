import { createFileRoute } from "@tanstack/react-router";
import { useEffect, useState } from "react";
import { toast } from "sonner";
import { TrendingDown, Gauge, Repeat2 } from "lucide-react";
import { DashboardLayout } from "@/components/seller/dashboard/DashboardLayout";
import { supabase } from "@/integrations/supabase/client";
import { dateTime, money } from "@/lib/sellerStats";
import { askText } from "@/lib/dialog";

export const Route = createFileRoute("/dashboard/ventes-perdues")({
  head: () => ({ meta: [{ title: "Ventes perdues — Amachia Seller" }, { name: "description", content: "Ventes transférées à un autre vendeur faute de stock." }] }),
  component: LostSalesPage,
});

type Item = { id: string; order_number: string; title: string; qty: number; amount: number; reason: string; reported_by: string; at: string; status: string; contest_status: string | null; contest_note: string | null; penalty: number };
type Data = { items: Item[]; received: number; rate_30d: number };

const CONTEST: Record<string, { label: string; cls: string }> = {
  pending: { label: "Contestation en cours", cls: "bg-amber-500/15 text-amber-500" },
  accepted: { label: "Contestation acceptée", cls: "bg-emerald-500/15 text-emerald-500" },
  rejected: { label: "Contestation refusée", cls: "bg-red-500/15 text-red-500" },
};

function LostSalesPage() {
  const [data, setData] = useState<Data | null>(null);
  const load = async () => { const { data } = await (supabase as any).rpc("seller_lost_sales"); setData(data as Data); };
  useEffect(() => { void load(); }, []);

  async function contest(it: Item) {
    const note = await askText({ title: "Contester cette indisponibilité", message: "Expliquez pourquoi (ex. « j'avais le produit en boutique »). Amachia examinera votre demande.", placeholder: "Votre explication", confirmLabel: "Envoyer" });
    if (!note?.trim()) return;
    const { error } = await (supabase as any).rpc("seller_contest", { _r: it.id, _note: note });
    if (error) return toast.error(error.message);
    toast.success("Contestation envoyée à Amachia.");
    void load();
  }

  const items = data?.items ?? [];
  const lostTotal = items.filter((i) => i.status === "confirmed" || i.status === "failed").reduce((s, i) => s + i.amount, 0);
  return (
    <DashboardLayout title="Ventes perdues" subtitle="Commandes transférées à un autre vendeur parce que le produit n'était plus disponible.">
      <div className="grid gap-3 sm:grid-cols-3">
        <div className="rounded-2xl border border-border bg-card p-4"><p className="flex items-center gap-1.5 text-xs text-muted-foreground"><TrendingDown size={14} />Ventes perdues</p><p className="mt-1 text-2xl font-extrabold">{items.length}</p><p className="text-xs text-muted-foreground">{money(lostTotal)}</p></div>
        <div className="rounded-2xl border border-border bg-card p-4"><p className="flex items-center gap-1.5 text-xs text-muted-foreground"><Gauge size={14} />Taux de ruptures (30 jours)</p><p className={`mt-1 text-2xl font-extrabold ${(data?.rate_30d ?? 0) > 5 ? "text-red-500" : ""}`}>{data ? `${data.rate_30d} %` : "…"}</p><p className="text-xs text-muted-foreground">des articles commandés chez vous</p></div>
        <div className="rounded-2xl border border-border bg-card p-4"><p className="flex items-center gap-1.5 text-xs text-muted-foreground"><Repeat2 size={14} />Ventes reçues d'autres vendeurs</p><p className="mt-1 text-2xl font-extrabold">{data?.received ?? "…"}</p><p className="text-xs text-muted-foreground">grâce à votre stock à jour</p></div>
      </div>
      <p className="mt-4 rounded-2xl bg-primary/10 p-3 text-sm">Mettez votre stock à jour (bouton « En rupture » sur chaque produit) pour éviter de perdre des ventes : un livreur ne se déplace jamais pour rien.</p>

      <div className="mt-5 space-y-3">
        {data && items.length === 0 && <p className="rounded-2xl border border-border bg-card p-6 text-center text-sm text-muted-foreground">Aucune vente perdue. Bravo !</p>}
        {items.map((it) => (
          <div key={it.id} className="rounded-2xl border border-border bg-card p-4">
            <div className="flex flex-wrap items-start justify-between gap-2">
              <div className="min-w-0">
                <p className="text-sm font-bold">{it.qty} × {it.title}</p>
                <p className="text-xs text-muted-foreground">Commande {it.order_number} · {dateTime(it.at)}</p>
              </div>
              <p className="tabular text-sm font-bold text-red-500">− {money(it.amount)}</p>
            </div>
            <p className="mt-2 text-sm">Motif : <b>{it.reason}</b> {it.reported_by === "courier" ? "(signalé par le livreur)" : it.reported_by === "seller" ? "(signalé par vous)" : "(Amachia)"}</p>
            {it.penalty > 0 && <p className="mt-1 text-sm text-red-500">Pénalité : {money(it.penalty)}</p>}
            <div className="mt-3 flex flex-wrap items-center gap-2">
              {it.contest_status ? <span className={`rounded-full px-3 py-1 text-xs font-semibold ${CONTEST[it.contest_status]?.cls}`}>{CONTEST[it.contest_status]?.label}</span>
                : it.reported_by !== "seller" && <button onClick={() => void contest(it)} className="rounded-full border border-border px-3 py-1.5 text-xs font-semibold hover:bg-secondary">Contester</button>}
            </div>
          </div>
        ))}
      </div>
    </DashboardLayout>
  );
}
