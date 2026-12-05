import { toast } from "sonner";
import { useEffect, useState } from "react";
import { imgProps } from "@/lib/img";
import { SpecTable } from "@/components/seller/ui/SpecTable";
import { Barcode, printLabels } from "@/components/seller/Barcode";
import { Check, Printer } from "lucide-react";
import { IconFermer as X, IconLocalisation as MapPin, IconCarteBancaire as CreditCard, IconHorloge as Clock, IconCompte as User, IconColis as Package, IconCadenas as Lock } from "@/components/icons/AmachiaIcons";
import { supabase } from "@/integrations/supabase/client";
import { dateTime, money } from "@/lib/sellerStats";
import { askConfirm } from "@/lib/dialog";

/** Ligne de commande telle que le vendeur la voit (vue seller_orders, sans téléphone du client). */
export interface SellerOrderLine {
  id: string;
  order_id: string;
  order_number: string;
  customer_name: string;
  delivery_area: string | null;
  product_title: string;
  product_image: string | null;
  color: string | null;
  options: string | null;
  quantity: number;
  unit_price: number;
  amount: number;
  discount?: number;
  coupon_code?: string | null;
  payment_method: string;
  status: string;
  created_at: string;
  sku?: string | null;
  transferred?: boolean;
  lost?: boolean;
  stock_confirmed_at?: string | null;
}

export const ORDER_FIELDS = "id,order_id,order_number,customer_name,delivery_area,product_title,product_image,color,options,quantity,unit_price,amount,discount,coupon_code,payment_method,status,created_at,sku,transferred,lost,stock_confirmed_at";

export const ORDER_STATUS: Record<string, { label: string; cls: string }> = {
  pending: { label: "Commande reçue", cls: "bg-amber-500/15 text-amber-400" },
  preparing: { label: "En préparation", cls: "bg-blue-500/15 text-blue-400" },
  shipped: { label: "En cours de livraison", cls: "bg-violet-500/15 text-violet-400" },
  delivered: { label: "Livrée", cls: "bg-emerald-500/15 text-emerald-400" },
  cancelled: { label: "Annulée", cls: "bg-red-500/15 text-red-400" },
};

/**
 * Suivi du statut, en lecture seule : le statut est décidé par Amachia depuis l'espace admin
 * et s'actualise ici en direct (rien n'est cliquable).
 */
const STEPS = ["pending", "preparing", "shipped", "delivered"] as const;
export function OrderStatusTrack({ status, compact = false }: { status: string; compact?: boolean }) {
  if (status === "cancelled") return <span className="inline-flex items-center gap-1 rounded-full bg-red-500/15 px-2.5 py-1 text-xs font-semibold text-red-400"><X size={12} /> Annulée par Amachia</span>;
  const cur = Math.max(0, STEPS.indexOf(status as (typeof STEPS)[number]));
  // dernière étape atteinte (livrée) : elle est terminée, donc cochée elle aussi
  const done = (i: number) => i < cur || (i === cur && cur === STEPS.length - 1);
  return (
    <div aria-label={`Statut : ${ORDER_STATUS[status]?.label ?? status} (géré par Amachia)`} title="Statut géré par Amachia, mis à jour en direct" className="pointer-events-none select-none">
      <div className="flex items-center">
        {STEPS.map((s, i) => (
          <div key={s} className="flex items-center">
            <span className={`grid shrink-0 place-items-center rounded-full ${compact ? "h-4 w-4" : "h-5 w-5"} ${i <= cur ? "bg-primary text-black" : "bg-secondary text-muted-foreground"} ${i === cur && !done(i) ? "ring-2 ring-primary/40" : ""}`}>{done(i) ? <Check size={compact ? 9 : 11} strokeWidth={3} /> : <span className="h-1.5 w-1.5 rounded-full bg-current" />}</span>
            {i < STEPS.length - 1 && <span className={`h-0.5 ${compact ? "w-4 sm:w-6" : "w-6 sm:w-10"} ${i < cur ? "bg-primary" : "bg-secondary"}`} />}
          </div>
        ))}
      </div>
      <p className={`mt-1 flex items-center gap-1 ${compact ? "text-[10px]" : "text-[11px]"} text-muted-foreground`}><Lock size={compact ? 9 : 10} /><b className="text-foreground">{ORDER_STATUS[status]?.label ?? status}</b> · géré par Amachia</p>
    </div>
  );
}

export const colorName = (c: string | null) => (c ? c.replace(/\s*#[0-9a-f]{3,8}$/i, "") : "");

/**
 * Détail d'une commande pour le vendeur : tous ses articles de cette commande,
 * client (nom et quartier uniquement), paiement, date et heure, statut (décidé par Amachia, en lecture seule).
 */
export function OrderDetailModal({ line, onClose, onChanged }: { line: SellerOrderLine; onClose: () => void; onChanged?: () => void }) {
  const [lines, setLines] = useState<SellerOrderLine[]>([line]);

  useEffect(() => {
    let alive = true;
    void (supabase as any).from("seller_orders").select(ORDER_FIELDS).eq("order_id", line.order_id).order("created_at")
      .then(({ data }: { data: SellerOrderLine[] | null }) => { if (alive && data?.length) setLines(data); });
    const reload = () => (supabase as any).from("seller_orders").select(ORDER_FIELDS).eq("order_id", line.order_id).order("created_at")
      .then(({ data }: { data: SellerOrderLine[] | null }) => { if (alive && data?.length) { setLines(data); onChanged?.(); } });
    // le statut change dans l'admin : mise à jour immédiate
    const ch = supabase.channel(`order-status:${line.order_id}`)
      .on("postgres_changes", { event: "UPDATE", schema: "public", table: "order_items", filter: `order_id=eq.${line.order_id}` }, () => void reload())
      .subscribe();
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && onClose();
    window.addEventListener("keydown", onKey);
    return () => { alive = false; window.removeEventListener("keydown", onKey); void supabase.removeChannel(ch); };
  }, [line.order_id, onClose]);

  const total = lines.filter((l) => l.status !== "cancelled").reduce((s, l) => s + Number(l.amount), 0);

  return (
    <div className="fixed inset-0 z-[120] grid place-items-end bg-black/60 backdrop-blur-sm sm:place-items-center sm:p-4" onClick={onClose}>
      <div className="max-h-[92vh] w-full max-w-xl overflow-y-auto rounded-t-2xl border border-border bg-card sm:rounded-2xl" onClick={(e) => e.stopPropagation()}>
        <div className="sticky top-0 flex items-start justify-between gap-3 border-b border-border bg-card p-5">
          <div>
            <p className="text-xs text-muted-foreground">Commande</p>
            <h3 className="text-lg font-bold">{line.order_number}</h3>
          </div>
          <button onClick={onClose} className="grid h-8 w-8 place-items-center rounded-full hover:bg-secondary" aria-label="Fermer"><X size={16} /></button>
        </div>

        <div className="p-5">
          <SpecTable head={["Information", "Détail"]} minWidth={280} rows={[
            { label: <span className="inline-flex items-center gap-1.5"><Clock size={13} className="text-primary" /> Passée le</span>, value: <span className="whitespace-normal">{dateTime(line.created_at)}</span> },
            { label: <span className="inline-flex items-center gap-1.5"><User size={13} className="text-primary" /> Client</span>, value: <span className="block max-w-[200px] truncate">{line.customer_name}</span> },
            { label: <span className="inline-flex items-center gap-1.5"><MapPin size={13} className="text-primary" /> Livraison</span>, value: <span className="block max-w-[200px] truncate">{line.delivery_area || "Non précisée"}</span> },
            { label: <span className="inline-flex items-center gap-1.5"><CreditCard size={13} className="text-primary" /> Paiement</span>, value: line.payment_method },
          ]} />
        </div>

        <div className="space-y-3 px-5 pb-2">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <p className="flex items-center gap-2 text-sm font-bold"><Package size={15} className="text-primary" /> Article{lines.length > 1 ? "s" : ""} de votre boutique</p>
            {lines.some((l) => l.sku && l.status !== "cancelled") && (
              <button type="button" onClick={() => { if (!printLabels(lines.filter((l) => l.sku && l.status !== "cancelled").map((l) => ({ sku: l.sku!, title: l.product_title, qty: l.quantity })), line.order_number)) toast.error("Autorisez les fenêtres pour imprimer les étiquettes"); }}
                className="flex items-center gap-1.5 rounded-full border border-border px-3 py-1.5 text-xs font-semibold hover:border-primary hover:text-primary"><Printer size={13} /> Imprimer les étiquettes</button>
            )}
          </div>
          {lines.map((l) => {
            const st = ORDER_STATUS[l.status] ?? ORDER_STATUS.pending;
            return (
              <div key={l.id} className="rounded-xl border border-border p-3">
              <div className="flex gap-3">
                <div className="h-16 w-16 shrink-0 overflow-hidden rounded-lg bg-white">
                  {l.product_image ? <img {...imgProps(l.product_image, { width: 128 })} alt="" className="h-full w-full object-cover" /> : <div className="grid h-full w-full place-items-center text-muted-foreground"><Package size={18} /></div>}
                </div>
                <div className="min-w-0 flex-1">
                  <p className="line-clamp-2 text-sm font-semibold">{l.product_title}</p>
                  {(l.color || l.options) && <p className="text-xs text-primary">{[l.color ? `Couleur : ${colorName(l.color)}` : "", l.options ?? ""].filter(Boolean).join(" · ")}</p>}
                  <p className="mt-0.5 text-xs text-muted-foreground">{l.quantity} × {money(Number(l.unit_price))}{Number(l.discount) > 0 && <> − coupon {l.coupon_code} {money(Number(l.discount))}</>} = <b className="text-foreground">{money(Number(l.amount))}</b></p>
                  {l.transferred && <span className="mt-1 inline-flex rounded-full bg-sky-500/15 px-2.5 py-0.5 text-[11px] font-semibold text-sky-500">Commande transférée</span>}
                  {l.lost ? <span className="mt-2 inline-flex rounded-full bg-red-500/15 px-2.5 py-1 text-xs font-semibold text-red-500">Vente perdue : transférée à un autre vendeur</span>
                    : <div className="mt-2"><OrderStatusTrack status={l.status} /></div>}
                  {!l.lost && (l.status === "pending" || l.status === "preparing") && <StockActions line={l} />}
                  {l.sku && <SkuBlock sku={l.sku} className="mt-2 hidden sm:flex" />}
                </div>
              </div>
              {/* mobile : le bloc du code-barres prend toute la largeur, aligné sur l'image */}
              {l.sku && <SkuBlock sku={l.sku} className="mt-3 flex sm:hidden" />}
              </div>
            );
          })}
          <ShipStepsBlock orderId={line.order_id} />
        </div>

        <div className="border-t border-border p-5">
          <p className="mb-2 text-sm font-bold">Montant pour votre boutique</p>
          <SpecTable ops head={["Élément", "Montant"]} minWidth={300} rows={lines.flatMap((l) => [
            { label: <span className="block max-w-[220px] truncate">{l.quantity} × {l.product_title}</span>, op: "+" as const, value: money(Number(l.quantity) * Number(l.unit_price)) },
            ...(Number(l.discount) > 0 ? [{ label: `Coupon ${l.coupon_code ?? ""}`.trim(), op: "−" as const, value: money(Number(l.discount)) }] : []),
            ...(l.status === "cancelled" ? [{ label: "Article annulé (non compté)", op: "−" as const, value: money(Number(l.amount)) }] : []),
          ])} total={{ label: "Total pour votre boutique", value: money(total) }} />
        </div>
        <p className="px-5 pb-5 text-[11px] text-muted-foreground">
          Le statut de la commande est géré par Amachia et se met à jour ici automatiquement. Les coordonnées du client ne sont pas communiquées : la livraison est organisée par Amachia.
        </p>
      </div>
    </div>
  );
}

/** Code-barres (SKU) du produit, scanné par le livreur avant d'emporter le colis. */
function SkuBlock({ sku, className }: { sku: string; className: string }) {
  return (
    <div className={`${className} flex-col items-stretch gap-2 rounded-xl bg-white p-3 sm:flex-row sm:items-center`}>
      <Barcode code={sku} className="h-20 w-full shrink-0 sm:h-16 sm:w-52" />
      <p className="text-xs leading-snug text-neutral-700">Le livreur scanne ce code-barres avant d'emporter le produit. Collez l'étiquette sur l'emballage.</p>
    </div>
  );
}

/** Confirmation du stock (ou rupture signalée : Amachia cherche aussitôt le produit chez un autre vendeur). */
function StockActions({ line }: { line: SellerOrderLine }) {
  const [done, setDone] = useState<null | "ok" | "out">(line.stock_confirmed_at ? "ok" : null);
  const [busy, setBusy] = useState(false);
  async function confirmStock() {
    setBusy(true);
    const { error } = await (supabase as any).rpc("seller_confirm_stock", { _item: line.id });
    setBusy(false);
    if (error) return toast.error(error.message);
    setDone("ok"); toast.success("Stock confirmé.");
  }
  async function out() {
    const ok = await askConfirm({ title: "Vous n'avez plus ce produit ?", message: "Amachia va chercher le même produit chez un autre vendeur. Cette vente vous sera retirée et votre stock passera à zéro.", confirmLabel: "Oui, je ne l'ai plus", danger: true });
    if (!ok) return;
    setBusy(true);
    const { error } = await (supabase as any).rpc("seller_report_unavailable", { _item: line.id, _reason: "Rupture de stock", _key: crypto.randomUUID() });
    setBusy(false);
    if (error) return toast.error(error.message);
    setDone("out"); toast.info("Merci de l'avoir signalé : un autre vendeur est sollicité.");
  }
  if (done === "out") return <p className="mt-2 text-xs text-muted-foreground">Rupture signalée : recherche d'un autre vendeur en cours.</p>;
  return (
    <div className="mt-2 flex flex-wrap gap-2">
      {done === "ok" ? <span className="inline-flex items-center rounded-full bg-emerald-500/15 px-2.5 py-1 text-xs font-semibold text-emerald-500">Stock confirmé</span>
        : <button disabled={busy} onClick={() => void confirmStock()} className="rounded-full bg-primary px-3 py-1.5 text-xs font-bold text-black disabled:opacity-60">Confirmer le stock</button>}
      <button disabled={busy} onClick={() => void out()} className="rounded-full border border-border px-3 py-1.5 text-xs font-semibold hover:bg-secondary disabled:opacity-60">Je n'ai plus ce produit</button>
    </div>
  );
}

/** Commande expédiée par agence (hors Yaoundé / Douala) : étapes de l'expédition, en lecture seule. */
type ShipSteps = { mode: "local" | "agency"; steps: { id: string; label: string; done: boolean; at: string | null }[]; current: string | null; agency: string | null; city: string | null };
export function ShipStepsBlock({ orderId }: { orderId: string }) {
  const [st, setSt] = useState<ShipSteps | null>(null);
  useEffect(() => {
    let alive = true;
    const load = () => void (supabase as any).rpc("seller_order_steps", { _order: orderId }).then(({ data }: { data: ShipSteps | null }) => { if (alive) setSt(data); });
    load();
    const t = window.setInterval(load, 30_000);
    return () => { alive = false; window.clearInterval(t); };
  }, [orderId]);
  if (!st || st.mode !== "agency") return null;
  return (
    <div className="mt-4 rounded-xl border border-border p-4 text-sm">
      <p className="font-semibold">Commande expédiée par agence{st.agency ? ` (${st.agency})` : ""} vers {st.city}</p>
      <p className="mb-3 text-xs text-muted-foreground">Votre part est terminée quand le livreur dépose le colis à l'agence. Amachia suit ensuite l'expédition jusqu'au retrait par le client.</p>
      <ol className="space-y-1.5">
        {st.steps.map((s) => (
          <li key={s.id} className="flex items-start gap-2">
            <span className={`mt-0.5 grid h-5 w-5 shrink-0 place-items-center rounded-full ${s.done ? "bg-primary text-black" : "bg-secondary text-muted-foreground"}`}>{s.done ? <Check size={11} strokeWidth={3} /> : null}</span>
            <span className={s.done ? "" : "text-muted-foreground"}>{s.label}{s.at ? <span className="text-xs text-muted-foreground"> · {new Date(s.at).toLocaleString("fr-FR", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit", timeZone: "Africa/Douala" })}</span> : null}</span>
          </li>
        ))}
      </ol>
    </div>
  );
}
