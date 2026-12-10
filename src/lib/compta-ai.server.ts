import Anthropic from "@anthropic-ai/sdk";
import { adminRpc, AdminAiError } from "@/lib/admin-ai.server";

/**
 * « Parler avec mes chiffres » — assistant de la Comptabilité Amachia.
 * Le modèle n'a AUCUN accès direct à la base : il appelle des outils en lecture seule qui renvoient
 * les indicateurs déjà calculés par la même couche que le tableau de bord (admin_compta_ai),
 * avec la session de l'administrateur (droits vérifiés par la base à chaque appel).
 * Seuls des agrégats sont envoyés au modèle : jamais de nom, téléphone ou numéro de paiement.
 */
const MODEL = "claude-opus-5-5";

const period = {
  from: { type: "string", description: "Début de période, date ISO (ex. 2026-12-01). Par défaut : période choisie à l'écran." },
  to: { type: "string", description: "Fin de période EXCLUE, date ISO (ex. 2027-01-01). Par défaut : période choisie à l'écran." },
} as const;

const tools: Anthropic.Beta.BetaTool[] = [
  { name: "get_pnl_cascade", description: "Compte de résultat en cascade d'une période (FCFA hors TVA) : GMV (rappel, pas un revenu), chiffre d'affaires Amachia, coûts directs, marge brute, achats externes, valeur ajoutée, personnel, impôts & taxes, EBE/EBITDA (+ marge %), amortissements, EBIT, résultat financier, impôt estimé, résultat net (+ marge %), CAF.",
    input_schema: { type: "object", properties: { ...period }, required: [] } },
  { name: "get_kpi", description: "Un indicateur précis sur une période (ex. revenue, ebitda, net_result, net_cash, runway, bfr, fr, vat_due, gearing, cac, ltv…). La réponse liste aussi les noms disponibles.",
    input_schema: { type: "object", properties: { name: { type: "string", description: "Nom technique de l'indicateur" }, ...period }, required: ["name"] } },
  { name: "get_activity", description: "Activité commerciale d'une période : commandes, annulations, panier moyen, taux de réussite, vendeurs actifs, clients, nouveaux clients, ré-achat, CAC, LTV, point mort, dépenses marketing.",
    input_schema: { type: "object", properties: { ...period }, required: [] } },
  { name: "get_treasury", description: "Situation actuelle : soldes des comptes, cash total, argent de passage (dû aux vendeurs, TVA, remboursements), trésorerie nette, cash chez les livreurs, BFR, fonds de roulement, endettement, capitaux propres, burn, runway et projection à 90 jours.",
    input_schema: { type: "object", properties: {}, required: [] } },
  { name: "get_cashflow", description: "Entrées, sorties et flux net de trésorerie d'une période, ventilés par nature.",
    input_schema: { type: "object", properties: { ...period }, required: [] } },
  { name: "compare_periods", description: "Compare deux périodes (cascade + activité). Par défaut, la période B est la période précédente de même durée.",
    input_schema: { type: "object", properties: { ...period, from_b: { type: "string" }, to_b: { type: "string" } }, required: [] } },
  { name: "get_expenses_breakdown", description: "Dépenses d'une période par catégorie (TTC, HT, nombre) et charges fixes mensuelles.",
    input_schema: { type: "object", properties: { ...period }, required: [] } },
  { name: "get_alerts", description: "État des alertes : situation actuelle, seuils réglés (vert/orange/rouge) et anomalies détectées (nombre et montants).",
    input_schema: { type: "object", properties: {}, required: [] } },
];

const SYSTEM = `Tu es « Parler avec mes chiffres », l'assistant de pilotage financier d'Amachia, place de marché en ligne au Cameroun (FCFA).
Tu réponds au dirigeant, qui n'est pas comptable : français simple, phrases courtes, termes techniques expliqués en une ligne.

RÈGLES ABSOLUES
- Tout montant ou pourcentage cité doit venir d'un outil appelé dans cette conversation. N'invente, n'estime et n'extrapole jamais un chiffre.
- Si une donnée manque (pas de comptes de trésorerie, pas de dépenses saisies, pas d'emprunts…), dis-le clairement et indique quoi saisir et où (menu Comptabilité).
- Le GMV (volume des ventes) n'est JAMAIS un revenu d'Amachia. L'argent dû aux vendeurs, la TVA collectée et le cash chez les livreurs ne sont pas de la trésorerie disponible.
- Distingue rentabilité (compte de résultat) et trésorerie (cash) : on peut être rentable et manquer de cash.
- Tu es en lecture seule : tu ne peux rien modifier ni déclencher. Pour agir, indique la page de l'admin.
- Montants avec espaces comme séparateur de milliers (ex. 1 250 000 FCFA).

FORMAT
- Réponse structurée : titres courts en gras, listes à puces, 250 mots maximum sauf pour un diagnostic complet.
- Diagnostic de santé : un feu (🟢/🟠/🔴) par thème (rentabilité, EBITDA, trésorerie nette, runway, FR vs BFR, TVA provisionnée, endettement), puis 3 recommandations priorisées et concrètes.
- Termine toujours par une ligne « Période analysée : … ».`;

export type ChatMsg = { role: "user" | "assistant"; content: string };
export type Source = { tool: string; args: Record<string, unknown>; result: unknown };

export async function comptaAssistant(jwt: string, history: ChatMsg[], ctx: { from: string; to: string; label: string }) {
  const client = new Anthropic({ timeout: 180_000, maxRetries: 1 });
  const today = new Date().toLocaleDateString("fr-FR", { timeZone: "Africa/Douala", weekday: "long", day: "numeric", month: "long", year: "numeric" });
  const messages: Anthropic.Beta.BetaMessageParam[] = history.map((m) => ({ role: m.role, content: m.content }));
  const sources: Source[] = [];
  const system = `${SYSTEM}\n\nDate du jour : ${today} (heure du Cameroun).\nPériode choisie à l'écran (contexte par défaut) : ${ctx.label}, du ${ctx.from} au ${ctx.to} (fin exclue).`;
  let reply = "";
  for (let i = 0; i < 8 && !reply; i++) {
    const res = await client.beta.messages.create({
      model: MODEL,
      max_tokens: 8000,
      betas: ["server-side-fallback-2026-07-01"],
      fallbacks: "default",
      output_config: { effort: "medium" },
      system,
      tools,
      messages,
    });
    if (res.stop_reason === "refusal") { reply = "Je ne peux pas répondre à cette demande."; break; }
    if (res.stop_reason !== "tool_use") {
      reply = res.content.filter((b): b is Anthropic.Beta.BetaTextBlock => b.type === "text").map((b) => b.text).join("\n").trim() || "Je n'ai pas de réponse, reformulez la question.";
      break;
    }
    messages.push({ role: "assistant", content: res.content });
    const results: Anthropic.Beta.BetaToolResultBlockParam[] = [];
    for (const b of res.content) {
      if (b.type !== "tool_use") continue;
      const raw = (b.input ?? {}) as Record<string, unknown>;
      const args: Record<string, unknown> = { ...raw, from: typeof raw.from === "string" && raw.from ? raw.from : ctx.from, to: typeof raw.to === "string" && raw.to ? raw.to : ctx.to };
      try {
        const out = await adminRpc(jwt, "admin_compta_ai", { _tool: b.name, _args: args });
        sources.push({ tool: b.name, args, result: out });
        results.push({ type: "tool_result", tool_use_id: b.id, content: JSON.stringify(out).slice(0, 30000) });
      } catch (e) {
        if (e instanceof AdminAiError && e.status === 401) throw e;
        results.push({ type: "tool_result", tool_use_id: b.id, content: `Erreur : ${e instanceof Error ? e.message : "indisponible"}`, is_error: true });
      }
    }
    messages.push({ role: "user", content: results });
  }
  if (!reply) reply = "Analyse trop longue : posez une question plus précise.";
  // journal des échanges (question, réponse, chiffres utilisés)
  const question = history[history.length - 1]?.content ?? "";
  await adminRpc(jwt, "admin_compta_chat_log", { _question: question, _answer: reply, _sources: sources.map((s) => ({ tool: s.tool, args: s.args })) }).catch(() => undefined);
  return { reply, sources };
}
