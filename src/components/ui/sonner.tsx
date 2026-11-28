import { Toaster as Sonner } from "sonner";
import { CheckCircle2, XCircle, Info, AlertTriangle, Loader2 } from "lucide-react";

type ToasterProps = React.ComponentProps<typeof Sonner>;

/**
 * Notifications de l'espace vendeur (« Enregistré », « Produit publié »…) : grandes cartes premium,
 * en haut au centre, avec une icône ronde colorée et un liseré lumineux — bien visibles sur mobile comme sur ordinateur.
 */
const ring = "grid h-10 w-10 shrink-0 place-items-center rounded-full shadow-[0_0_0_6px_var(--tw-shadow-color)]";
const Toaster = ({ ...props }: ToasterProps) => {
  return (
    <Sonner
      className="toaster group"
      position="top-center"
      duration={4500}
      gap={10}
      offset={18}
      icons={{
        success: <span className={`${ring} bg-gradient-to-br from-emerald-400 to-emerald-600 text-white shadow-emerald-500/20`}><CheckCircle2 size={22} strokeWidth={2.4} /></span>,
        error: <span className={`${ring} bg-gradient-to-br from-rose-400 to-red-600 text-white shadow-red-500/20`}><XCircle size={22} strokeWidth={2.4} /></span>,
        info: <span className={`${ring} bg-gradient-to-br from-sky-400 to-blue-600 text-white shadow-sky-500/20`}><Info size={22} strokeWidth={2.4} /></span>,
        warning: <span className={`${ring} bg-gradient-to-br from-amber-300 to-orange-500 text-black shadow-amber-500/20`}><AlertTriangle size={21} strokeWidth={2.4} /></span>,
        loading: <span className={`${ring} bg-secondary text-primary shadow-transparent`}><Loader2 size={20} className="animate-spin" /></span>,
      }}
      toastOptions={{
        classNames: {
          toast:
            "group toast !w-[min(92vw,420px)] !items-center !gap-3.5 !rounded-2xl !border !px-4 !py-3.5 backdrop-blur-xl group-[.toaster]:bg-card/95 group-[.toaster]:text-foreground group-[.toaster]:border-border group-[.toaster]:shadow-[0_24px_60px_-12px_rgba(0,0,0,0.45)]",
          success: "!border-emerald-500/50 !shadow-[0_24px_60px_-12px_rgba(16,185,129,0.35)] before:absolute before:inset-y-3 before:left-0 before:w-1 before:rounded-r-full before:bg-emerald-500",
          error: "!border-red-500/50 !shadow-[0_24px_60px_-12px_rgba(239,68,68,0.35)] before:absolute before:inset-y-3 before:left-0 before:w-1 before:rounded-r-full before:bg-red-500",
          info: "!border-sky-500/40 before:absolute before:inset-y-3 before:left-0 before:w-1 before:rounded-r-full before:bg-sky-500",
          warning: "!border-amber-500/50 before:absolute before:inset-y-3 before:left-0 before:w-1 before:rounded-r-full before:bg-amber-500",
          icon: "!m-0 !h-10 !w-10",
          title: "!text-[15px] !font-bold !leading-snug",
          description: "!text-[13px] group-[.toast]:text-muted-foreground",
          actionButton: "group-[.toast]:bg-primary group-[.toast]:text-black !rounded-full !font-semibold",
          cancelButton: "group-[.toast]:bg-muted group-[.toast]:text-muted-foreground",
          closeButton: "!bg-card !border-border",
        },
      }}
      {...props}
    />
  );
};

export { Toaster };
