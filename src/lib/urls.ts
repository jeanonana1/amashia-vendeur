/**
 * Adresses publiques d'Amachia (copie de la logique du site client, src/lib/urls.ts et src/lib/slug.ts).
 * Produit : /{slug}/p/{numéro} ; boutique : /boutique/{slug} ; lien court : {SHORT_LINK_BASE_URL}/{code}.
 */
export const SITE_URL = "https://amachia.com";
export const SHORT_BASE = ((import.meta as unknown as { env?: Record<string, string> }).env?.VITE_SHORT_LINK_BASE_URL || "https://amachia.com/s").replace(/\/+$/, "");
export const shortUrl = (code: string) => `${SHORT_BASE}/${code}`;

const STOP = new Set(["le", "la", "les", "l", "un", "une", "des", "de", "du", "d", "et", "ou", "a", "au", "aux", "en", "pour", "par", "sur", "avec", "sans", "dans", "ce", "ces", "cet", "cette", "son", "sa", "ses", "votre", "vos", "notre", "nos", "the", "and", "of", "for", "with", "to", "in", "on"]);
export function slugify(input: string | null | undefined, maxWords = 8): string {
  const words = String(input ?? "").normalize("NFD").replace(/[̀-ͯ]/g, "").replace(/[œŒ]/g, "oe").replace(/[æÆ]/g, "ae").replace(/ß/g, "ss")
    .toLowerCase().replace(/['’`]/g, " ").replace(/[^a-z0-9]+/g, " ").trim().split(/\s+/).filter(Boolean);
  const kept = words.filter((w) => !STOP.has(w));
  return (kept.length ? kept : words).slice(0, maxWords).join("-") || "produit";
}
export const productUrl = (title: string, refNo: number) => `${SITE_URL}/${slugify(title)}/p/${refNo}`;
export const shopUrl = (slug: string) => `${SITE_URL}/boutique/${encodeURIComponent(slug)}`;
