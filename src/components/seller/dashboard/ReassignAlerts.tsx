import { useCallback, useEffect, useState } from "react";
import { Link } from "@tanstack/react-router";
import { toast } from "sonner";
import { Loader2, PackageCheck, PackageX, TrendingDown } from "lucide-react";
import { supabase } from "@/integrations/supabase/client";
import { playSound } from "@/lib/sound";
import { dateTime } from "@/lib/sellerStats";

type Request = { id: string; title: string; qty: number; color: string; size: string | null; client_price: number; your_price: number; expires_at: string; image: string | null; order_number: string };
type Lost = { id: string; order_number: string; title: string; qty: number; amount: number; reason: string; at: string; status: "confirmed" | "failed"; resolved_at: string | null; penalty: number };

const fcfa = (n: number) => `${Math.round(n).toLocaleString("fr-FR")} FCFA`;

/**
 * Fenêtres en direct, sur toutes les pages de l'espace vendeur :
 *  - « Nouvelle commande à confirmer » quand Amachia vous propose une vente transférée (compte à rebours) ;
 *  - « Vous avez perdu une vente » tant qu'elle n'a pas été lue (réapparaît à la connexion suivante).
 * Le vendeur ne voit jamais l'autre vendeur ni les coordonnées du client.
 */
export function ReassignAlerts({ uid }: { uid: string }) {
  const [requests, setRequests] = useState<Request[]>([]);
  const [lost, setLost] = useState<Lost[]>([]);
  const [busy, setBusy] = useState<string | null>(null);
  const [, tick] = useState(0);

  const load = useCallback(async () => {
    const { data } = await (supabase as any).rpc("seller_reassign_inbox");
    if (!data) return;
    setRequests((prev) => {
      const next = (data.requests ?? []) as Request[];
      if (next.some((r) => !prev.find((p) => p.id === r.id))) { try { playSound("notify"); } catch { /* son coupé */ } navigator.vibrate?.(400); }
      return next;
    });
    setLost((data.lost ?? []) as Lost[]);
  }, []);

  useEffect(() => {
    void load();
    const t = window.setInterval(() => void load(), 20_000);
    const ch = supabase.channel(`reassign:${uid}`)
      .on("postgres_changes", { event: "INSERT", schema: "public", table: "seller_notifications", filter: `owner_id=eq.${uid}` }, (p: any) => {
        const kind = p?.new?.kind;
        if (kind === "reassign_request" || kind === "lost_sale" || kind === "order") { void load(); window.dispatchEvent(new Event("amachia:balance-refresh")); }
      })
      .subscribe();
    return () => { window.clearInterval(t); void supabase.removeChannel(ch); };
  }, [uid, load]);

  // compte à rebours
  useEffect(() => { if (!requests.length) return; const t = window.setInterval(() => tick((n) => n + 1), 1000); return () => window.clearInterval(t); }, [requests.length]);

  async function answer(r: Request, has: boolean) {
    setBusy(r.id);
    const { data, error } = await (supabase as any).rpc("seller_reassign_answer", { _cand: r.id, _has: has });
    setBusy(null);
    if (error) return toast.error(error.message);
    if (data && data.ok === false) toast.info(data.message);
    else if (has) toast.success("Merci ! La commande est à vous.", { description: r.your_price > r.client_price ? "Le livreur va vous appeler pour le prix." : "Préparez le produit : un livreur arrive." });
    else toast.info("Noté. Votre stock pour ce produit a été mis à zéro.");
    window.dispatchEvent(new Event("amachia:balance-refresh"));
    void load();
  }

  async function seen(l: Lost) {
    await (supabase as any).rpc("seller_lost_seen", { _r: l.id });
    setLost((x) => x.filter((y) => y.id !== l.id));
  }

  const req = requests.find((r) => new Date(r.expires_at).getTime() > Date.now());
  const ls = !req ? lost[0] : undefined;
  if (!req && !ls) return null;

  if (req) {
    const left = Math.max(0, Math.floor((new Date(req.expires_at).getTime() - Date.now()) / 1000));
    return (
      <div className="fixed inset-0 z-[220] flex items-end justify-center bg-black/70 backdrop-blur-sm sm:items-center sm:p-4">
        <div className="w-full max-w-md rounded-t-3xl border border-border bg-card p-6 pb-[max(1.5rem,env(safe-area-inset-bottom))] shadow-2xl sm:rounded-3xl">
          <div className="flex items-center justify-between gap-3">
            <span className="grid h-12 w-12 place-items-center rounded-2xl bg-primary/15 text-primary"><PackageCheck size={24} /></span>
            <span className={`tabular rounded-full px-3 py-1 text-sm font-extrabold ${left < 120 ? "bg-red-500/15 text-red-500" : "bg-primary/15 text-primary"}`}>
              {String(Math.floor(left / 60)).padStart(2, "0")}:{String(left % 60).padStart(2, "0")}
            </span>
          </div>
          <h3 className="mt-4 text-xl font-extrabold">Nouvelle commande à confirmer</h3>
          <p className="mt-1 text-sm text-muted-foreground">Un livreur arrive. Confirmez votre stock avant la fin du compte à rebours.</p>
          <div className="mt-4 flex gap-3 rounded-2xl bg-secondary/60 p-3">
            {req.image && <img src={req.image} alt="" className="h-16 w-16 shrink-0 rounded-xl object-cover" />}
            <div className="min-w-0 text-sm">
              <p className="font-bold">{req.qty} × {req.title}</p>
              {(req.color || req.size) && <p className="text-xs text-muted-foreground">{[req.color, req.size].filter(Boolean).join(" · ")}</p>}
              <p className="mt-1 text-xs text-muted-foreground">Commande {req.order_number}</p>
            </div>
          </div>
          <dl className="mt-3 grid grid-cols-2 gap-1 text-sm">
            <dt className="text-muted-foreground">Prix payé par le client</dt><dd className="text-right font-bold tabular">{fcfa(req.client_price * req.qty)}</dd>
            <dt className="text-muted-foreground">Votre prix</dt><dd className={`text-right font-bold tabular ${req.your_price > req.client_price ? "text-red-500" : ""}`}>{fcfa(req.your_price * req.qty)}</dd>
          </dl>
          {req.your_price > req.client_price && <p className="mt-2 rounded-xl bg-amber-500/10 p-2.5 text-xs text-amber-600">Votre prix est plus élevé que celui payé par le client : le livreur vous appellera pour vous proposer le prix du client.</p>}
          {req.your_price < req.client_price && <p className="mt-2 text-xs text-muted-foreground">Vous êtes payé à votre prix ({fcfa(req.your_price * req.qty)}), commission Amachia habituelle déduite.</p>}
          <div className="mt-5 grid grid-cols-2 gap-2">
            <button disabled={!!busy} onClick={() => void answer(req, false)} className="flex h-12 items-center justify-center gap-1.5 rounded-full bg-secondary font-semibold disabled:opacity-60"><PackageX size={16} />Je ne l'ai pas</button>
            <button disabled={!!busy} onClick={() => void answer(req, true)} className="cta-sweep flex h-12 items-center justify-center gap-1.5 rounded-full bg-primary font-bold text-black disabled:opacity-60">{busy ? <Loader2 size={16} className="animate-spin" /> : <PackageCheck size={16} />}J'ai le produit</button>
          </div>
        </div>
      </div>
    );
  }

  const l = ls!;
  return (
    <div className="fixed inset-0 z-[220] flex items-end justify-center bg-black/70 backdrop-blur-sm sm:items-center sm:p-4">
      <div className="w-full max-w-md rounded-t-3xl border border-border bg-card p-6 pb-[max(1.5rem,env(safe-area-inset-bottom))] shadow-2xl sm:rounded-3xl">
        <span className="grid h-12 w-12 place-items-center rounded-2xl bg-red-500/15 text-red-500"><TrendingDown size={24} /></span>
        <h3 className="mt-4 text-xl font-extrabold">Vous avez perdu une vente</h3>
        <p className="mt-2 text-sm text-muted-foreground">
          La commande n° <b className="text-foreground">{l.order_number}</b> ({l.qty} × {l.title}, {fcfa(l.amount)}) {l.status === "failed"
            ? "n'a pas pu être honorée : l'article a été retiré de la commande du client."
            : "a été transférée à un autre vendeur."}
          {" "}Motif : <b className="text-foreground">{l.reason.toLowerCase()}</b>{l.at ? <>, signalé par le livreur le <b className="text-foreground">{dateTime(l.at)}</b></> : null}.
        </p>
        {l.penalty > 0 && <p className="mt-2 rounded-xl bg-red-500/10 p-2.5 text-sm text-red-500">Pénalité appliquée : {fcfa(l.penalty)} (déduite de votre solde).</p>}
        <p className="mt-3 text-xs text-muted-foreground">Conseil : mettez votre stock à jour pour éviter de perdre des ventes.</p>
        <div className="mt-5 grid grid-cols-2 gap-2">
          <Link to="/dashboard/ventes-perdues" onClick={() => void seen(l)} className="flex h-12 items-center justify-center rounded-full bg-secondary text-sm font-semibold">Voir le détail</Link>
          <button onClick={() => void seen(l)} className="cta-sweep h-12 rounded-full bg-primary font-bold text-black">J'ai compris</button>
        </div>
      </div>
    </div>
  );
}
