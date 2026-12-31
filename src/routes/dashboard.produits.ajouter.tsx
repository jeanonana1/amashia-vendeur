import { createPortal } from "react-dom";
import { createFileRoute, Link, useNavigate, useSearch } from "@tanstack/react-router";
import { askConfirm } from "@/lib/dialog";
import { imgProps } from "@/lib/img";
import { useEffect, useRef, useState, useMemo } from "react";
import { DashboardLayout } from "@/components/seller/dashboard/DashboardLayout";
import { Check, Layers, Cloud, FileText, TrendingUp, Sparkles } from "lucide-react";
import { IconRetour as ArrowLeft, IconSuivant as ArrowRight, IconImporter as Upload, IconFermer as X, IconColis as Package, IconStock as Boxes, IconPlus as Plus, IconSupprimer as Trash2, IconChevronGauche as ChevronLeft, IconChevronDroite as ChevronRight, IconEtoile as Star } from "@/components/icons/AmachiaIcons";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";
import { RichTextEditor } from "@/components/seller/dashboard/RichTextEditor";
import { ColorPicker, ColorSwatch, colorParts } from "@/components/seller/dashboard/ColorPicker";
import { compressImage, MAX_IMAGE_BYTES, tooHeavyMessage } from "@/lib/imageCompress";
import { AiSeoModal } from "@/components/seller/dashboard/AiSeoModal";
import { AiImageModal } from "@/components/seller/dashboard/AiImageModal";
import { PriceTipModal, charmPrice } from "@/components/seller/dashboard/PriceTipModal";
import { SpecTable } from "@/components/seller/ui/SpecTable";
import { Barcode } from "@/components/seller/Barcode";
import { detectSubcategoryFull } from "@/lib/autoCategory";
import { useTaxonomy } from "@/lib/categories";
import { Select } from "@/components/ui/app-select";

type ProductSearch = { id?: string; name?: string; ref?: string };

// Preset attributes with their default values
const DEFAULT_ATTR_PRESETS: Record<string, { values: string[]; type: "text" | "color" | "size" }> = {
  "Taille": { values: ["XS", "S", "M", "L", "XL", "XXL", "3XL"], type: "size" },
  "Pointure": { values: ["36", "37", "38", "39", "40", "41", "42", "43", "44", "45", "46"], type: "size" },
  "Couleur": { values: [], type: "color" },
  "Matière": { values: ["Coton", "Polyester", "Cuir", "Soie", "Laine", "Lin", "Jean", "Nylon", "Velours"], type: "text" },
  "Style": { values: ["Casual", "Sport", "Élégant", "Vintage", "Moderne"], type: "text" },
  "Capacité": { values: ["32 Go", "64 Go", "128 Go", "256 Go", "512 Go", "1 To", "2 To"], type: "text" },
  "Mémoire RAM": { values: ["2 Go", "4 Go", "6 Go", "8 Go", "12 Go", "16 Go", "32 Go"], type: "text" },
  "Poids": { values: [], type: "text" },
  "Volume": { values: [], type: "text" },
  "Genre": { values: ["Homme", "Femme", "Unisexe", "Enfant"], type: "text" },
  "Personnalisé": { values: [], type: "text" },
};

export const Route = createFileRoute("/dashboard/produits/ajouter")({
  head: () => ({ meta: [{ title: "Ajouter un produit — Amachia Seller" }, { name: "description", content: "Ajouter un produit : votre espace vendeur Amachia pour gérer votre activité." }, { property: "og:title", content: "Ajouter un produit — Amachia Seller" }, { property: "og:description", content: "Ajouter un produit : votre espace vendeur Amachia pour gérer votre activité." }, { property: "og:type", content: "website" }, { name: "twitter:card", content: "summary" }] }),
  validateSearch: (search: Record<string, unknown>): ProductSearch => ({
    id: typeof search.id === "string" ? search.id : undefined,
    // pré-remplissage depuis Amachia Insights (« Ajouter ce produit à ma boutique »)
    name: typeof search.name === "string" ? search.name.slice(0, 150) : undefined,
    ref: typeof search.ref === "string" && /^[0-9a-f-]{36}$/i.test(search.ref) ? search.ref : undefined,
  }),
  component: AddProductPage,
});

/** L'attribut est-il une couleur (« Couleur », « Couleurs », « Color ») ? */
function isColorAttr(name: string) {
  return /^(couleurs?|colou?rs?)$/i.test(name.trim());
}

const inp = "w-full bg-background border border-border rounded-xl px-4 py-3 text-sm focus:outline-none focus:border-primary";
const STEPS = ["Type", "Infos", "Médias", "Attributs", "Prix & Stock", "Aperçu"];
type ProductType = "simple" | "variable" | "virtual" | "bundle";
const TYPES = [
  { id: "simple", label: "Produit simple", desc: "Un seul SKU, prix fixe", icon: Package },
  { id: "variable", label: "Produit variable", desc: "Variantes (taille, couleur)", icon: Layers },
  { id: "virtual", label: "Produit virtuel", desc: "Téléchargeable / service", icon: Cloud },
  { id: "bundle", label: "Bundle / Pack", desc: "Plusieurs produits groupés", icon: Boxes },
] as const;

const SPEC_PRESETS: Record<string, string[]> = {
  "Électronique": ["Marque", "Modèle", "Mémoire RAM", "Stockage", "Processeur", "Écran", "Batterie", "Caméra", "Système d'exploitation", "Connectivité", "Garantie"],
  "Téléphones & Tablettes": ["Marque", "Modèle", "Mémoire RAM", "Stockage", "Écran", "Batterie", "Caméra", "OS", "Réseau", "Garantie"],
  "Ordinateurs": ["Marque", "Processeur", "RAM", "Stockage", "Carte graphique", "Écran", "Autonomie", "Système", "Garantie"],
  "Électroménager": ["Marque", "Modèle", "Puissance", "Capacité", "Consommation", "Dimensions", "Garantie"],
  "Mode": ["Marque", "Matière", "Coupe", "Saison", "Entretien", "Pays d'origine"],
  "Chaussures": ["Marque", "Pointure", "Matière", "Type de semelle", "Saison", "Entretien"],
  "Beauté": ["Marque", "Type de peau", "Volume", "Ingrédients", "Parfum", "Date de péremption"],
  "Maison & Décoration": ["Marque", "Dimensions", "Poids", "Matériau", "Couleur", "Style"],
  "Cuisine & Ustensiles": ["Marque", "Matière", "Capacité", "Dimensions", "Compatible lave-vaisselle"],
  "Alimentation": ["Marque", "Poids", "Ingrédients", "Date de péremption", "Conservation", "Origine"],
  "Bijoux & Accessoires": ["Matière", "Poids", "Pierre", "Longueur", "Certification"],
  "Bébé & Enfants": ["Marque", "Âge recommandé", "Matière", "Sécurité", "Entretien"],
  "Sport & Loisirs": ["Marque", "Matière", "Poids", "Dimensions", "Niveau"],
  "Automobile & Moto": ["Marque", "Modèle compatible", "Année", "Référence"],
  "Agriculture & Élevage": ["Marque", "Capacité", "Puissance", "Matériau", "Utilisation"],
  "Services": ["Durée", "Disponibilité", "Zone couverte"],
  "default": ["Marque", "Modèle", "Couleur", "Poids", "Dimensions", "Garantie"],
};
// sous-catégories de la nouvelle arborescence (mêmes caractéristiques que leur famille)
const ALIAS: Record<string, string> = {
  "Smartphones": "Téléphones & Tablettes", "Tablettes": "Téléphones & Tablettes", "Téléphones basiques": "Téléphones & Tablettes",
  "Ordinateurs portables": "Ordinateurs", "Ordinateurs de bureau": "Ordinateurs",
  "Réfrigérateurs & congélateurs": "Électroménager", "Cuisinières & fours": "Électroménager", "Machines à laver": "Électroménager",
  "Climatiseurs": "Électroménager", "Ventilateurs": "Électroménager", "Fontaines à eau": "Électroménager", "Petit électroménager": "Électroménager", "Fers à repasser": "Électroménager",
  "Vêtements Femme": "Mode", "Vêtements Homme": "Mode", "Mode Enfant": "Mode", "Mode africaine & pagne": "Mode", "Lingerie & sous-vêtements": "Mode",
  "Chaussures Femme": "Chaussures", "Chaussures Homme": "Chaussures", "Bijoux": "Bijoux & Accessoires", "Montres": "Bijoux & Accessoires",
  "Maquillage": "Beauté", "Soins du visage": "Beauté", "Soins du corps": "Beauté", "Soins des cheveux": "Beauté", "Parfums": "Beauté", "Hygiène": "Beauté",
  "Ustensiles de cuisine": "Cuisine & Ustensiles", "Vaisselle": "Cuisine & Ustensiles", "Décoration": "Maison & Décoration", "Meubles": "Maison & Décoration",
  "Épicerie": "Alimentation", "Boissons": "Alimentation", "Alimentation bébé": "Alimentation",
  "Puériculture": "Bébé & Enfants", "Vêtements bébé": "Bébé & Enfants", "Jouets & jeux": "Bébé & Enfants", "Couches & lingettes": "Bébé & Enfants",
  "Fitness & musculation": "Sport & Loisirs", "Football & sports collectifs": "Sport & Loisirs", "Vêtements de sport": "Sport & Loisirs", "Vélos & trottinettes": "Sport & Loisirs", "Camping & plein air": "Sport & Loisirs",
  "Accessoires auto": "Automobile & Moto", "Pièces auto": "Automobile & Moto", "Huiles & entretien": "Automobile & Moto", "Électronique auto": "Automobile & Moto", "Motos & accessoires moto": "Automobile & Moto",
};
for (const [k, v] of Object.entries(ALIAS)) if (!SPEC_PRESETS[k] && SPEC_PRESETS[v]) SPEC_PRESETS[k] = SPEC_PRESETS[v];

// Detect the product family from the TITLE to propose the right technical specs
const TITLE_SPECS: { re: RegExp; specs: string[] }[] = [
  { re: /(t[ée]l[ée]phone|smartphone|iphone|samsung galaxy|tecno|infinix|itel|redmi|xiaomi|oppo|huawei|pixel)/i, specs: ["Marque", "Modèle", "Mémoire RAM", "Stockage", "Écran", "Batterie", "Caméra", "Processeur", "OS", "Réseau", "Double SIM", "Garantie"] },
  { re: /(tablette|ipad)/i, specs: ["Marque", "Modèle", "Écran", "Mémoire RAM", "Stockage", "Batterie", "Connectivité", "OS", "Garantie"] },
  { re: /(ordinateur|laptop|pc portable|macbook|desktop)/i, specs: ["Marque", "Modèle", "Processeur", "RAM", "Stockage", "Carte graphique", "Écran", "Autonomie", "Système", "Poids", "Garantie"] },
  { re: /(t[ée]l[ée]vision|tv |smart tv|[ée]cran)/i, specs: ["Marque", "Modèle", "Taille d'écran", "Résolution", "Type de dalle", "Connectique", "Smart TV", "Garantie"] },
  { re: /(casque|[ée]couteur|airpods|enceinte|haut-parleur)/i, specs: ["Marque", "Modèle", "Type", "Autonomie", "Bluetooth", "Réduction de bruit", "Étanchéité", "Garantie"] },
  { re: /(montre|smartwatch)/i, specs: ["Marque", "Modèle", "Taille du boîtier", "Matière du bracelet", "Autonomie", "Étanchéité", "Capteurs", "Garantie"] },
  { re: /(chaussure|basket|sneaker|sandale|escarpin|nike|adidas|puma)/i, specs: ["Marque", "Modèle", "Pointure", "Matière", "Type de semelle", "Couleur", "Saison", "Entretien"] },
  { re: /(robe|chemise|t-shirt|pantalon|jean|veste|pull|jupe|costume|ensemble)/i, specs: ["Marque", "Matière", "Coupe", "Taille", "Couleur", "Saison", "Entretien", "Pays d'origine"] },
  { re: /(sac|valise|portefeuille|ceinture)/i, specs: ["Marque", "Matière", "Dimensions", "Capacité", "Nombre de compartiments", "Fermeture", "Couleur"] },
  { re: /(cr[èe]me|parfum|huile|savon|shampoing|maquillage|s[ée]rum)/i, specs: ["Marque", "Volume", "Type de peau", "Ingrédients", "Parfum", "Utilisation", "Date de péremption"] },
  { re: /(r[ée]frig[ée]rateur|cong[ée]lateur|machine [àa] laver|micro-onde|climatiseur|ventilateur|cuisini[èe]re|four)/i, specs: ["Marque", "Modèle", "Puissance", "Capacité", "Consommation", "Dimensions", "Installation", "Garantie"] },
  { re: /(mixeur|blender|bouilloire|ustensile|casserole|marmite|po[êe]le)/i, specs: ["Marque", "Matière", "Capacité", "Puissance", "Dimensions", "Compatible lave-vaisselle"] },
  { re: /(meuble|canap[ée]|table|chaise|lit|matelas|[ée]tag[èe]re)/i, specs: ["Marque", "Matériau", "Dimensions", "Poids", "Couleur", "Style", "Montage requis"] },
  { re: /(bijou|collier|bracelet|bague|boucle)/i, specs: ["Matière", "Pierre", "Longueur", "Poids", "Certification", "Couleur"] },
  { re: /(riz|huile|farine|sucre|caf[ée]|th[ée]|jus|miel|[ée]pice)/i, specs: ["Marque", "Poids", "Ingrédients", "Origine", "Conservation", "Date de péremption"] },
  { re: /(b[ée]b[ée]|jouet|couche|poussette|biberon)/i, specs: ["Marque", "Âge recommandé", "Matière", "Dimensions", "Sécurité", "Entretien"] },
  { re: /(v[ée]lo|ballon|halt[èe]re|tapis de course|sport)/i, specs: ["Marque", "Matière", "Poids", "Dimensions", "Niveau", "Garantie"] },
  { re: /(voiture|moto|pneu|batterie auto|pi[èe]ce)/i, specs: ["Marque", "Modèle compatible", "Année", "Référence", "Dimensions", "Garantie"] },
];

// Accessoires (coque, verre trempé, chargeur…) : reconnus AVANT l'appareil qu'ils accompagnent
// (« verre trempé pour iPhone » n'est pas un téléphone, « protection écran » n'est pas une télévision).
const ACCESSORY_SPECS: { re: RegExp; specs: string[] }[] = [
  { re: /(coque|[ée]tui|housse|verre tremp[ée]|film protect|protection [ée]cran|protège[- ][ée]cran)/i, specs: ["Marque", "Compatibilité", "Matière", "Couleur", "Dimensions"] },
  { re: /(chargeur|c[âa]ble|adaptateur|power ?bank|batterie externe|support t[ée]l[ée]phone)/i, specs: ["Marque", "Compatibilité", "Puissance", "Connectique", "Longueur", "Couleur"] },
  { re: /(souris|clavier|tapis de souris|cl[ée] usb|disque dur|carte m[ée]moire)/i, specs: ["Marque", "Modèle", "Connectivité", "Compatibilité", "Autonomie", "Couleur", "Garantie"] },
];

function specsForProduct(title: string, category?: string, description = ""): string[] {
  const t = (title || "").toLowerCase();
  const d = (description || "").replace(/<[^>]+>/g, " ").toLowerCase();
  const hit = ACCESSORY_SPECS.find((x) => x.re.test(t)) ?? TITLE_SPECS.find((x) => x.re.test(t))
    ?? ACCESSORY_SPECS.find((x) => x.re.test(d)) ?? TITLE_SPECS.find((x) => x.re.test(d));
  if (hit) return hit.specs;
  return (category && SPEC_PRESETS[category]) || SPEC_PRESETS.default!;
}

/** Valeurs trouvées TELLES QUELLES dans le titre ou la description (jamais inventées). */
const COLOR_WORDS = ["noir", "noire", "blanc", "blanche", "rouge", "bleu", "bleue", "vert", "verte", "jaune", "rose", "gris", "grise", "argent", "or", "doré", "dorée", "violet", "violette", "orange", "marron", "beige", "turquoise", "bordeaux"];
function extractSpecValues(title: string, description: string, names: string[], brands: string[]): Record<string, string> {
  const text = `${title} ${(description || "").replace(/<[^>]+>/g, " ")}`.replace(/\s+/g, " ");
  const low = text.toLowerCase();
  const out: Record<string, string> = {};
  const has = (n: string) => names.some((x) => x.toLowerCase() === n.toLowerCase());
  const put = (n: string, v: string | undefined) => { const k = names.find((x) => x.toLowerCase() === n.toLowerCase()); if (k && v) out[k] = v.trim(); };
  const brand = brands.find((b) => b.length > 1 && new RegExp(`(^|[^a-z0-9])${b.toLowerCase().replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}([^a-z0-9]|$)`).test(low));
  if (brand) put("Marque", brand);
  // référence du modèle : mot qui mêle lettres et chiffres (M-WL-OFF65, A15, RTX4060…), sans unité (Go, mAh, W…)
  const model = title.split(/[\s,;|()]+/).map((w) => w.replace(/^[^A-Za-z0-9]+|[^A-Za-z0-9]+$/g, ""))
    .find((w) => w.length >= 3 && /[a-z]/i.test(w) && /\d/.test(w) && !/^\d+(go|gb|to|tb|mah|w|mp|ml|l|kg|cm|mm|hz)$/i.test(w));
  if (model && has("Modèle")) put("Modèle", model);
  const ram = low.match(/(\d{1,2})\s?(go|gb)\s?(de\s)?ram/); if (ram) { put("Mémoire RAM", `${ram[1]} Go`); put("RAM", `${ram[1]} Go`); }
  const storage = [...low.matchAll(/(\d{2,4})\s?(go|gb|to|tb)\b(?!\s?(de\s)?ram)/g)].map((m) => ({ n: Number(m[1]) * (/t/.test(m[2]) ? 1000 : 1), raw: `${m[1]} ${/t/.test(m[2]) ? "To" : "Go"}` })).sort((a, b) => b.n - a.n)[0];
  if (storage) put("Stockage", storage.raw);
  const screen = low.match(/(\d{1,2}(?:[.,]\d)?)\s?("|pouces?|inch)/); if (screen) { put("Écran", `${screen[1].replace(",", ".")} pouces`); put("Taille d'écran", `${screen[1].replace(",", ".")} pouces`); }
  const batt = low.match(/(\d{3,5})\s?mah/); if (batt) put("Batterie", `${batt[1]} mAh`);
  const cam = low.match(/(\d{1,3})\s?mp\b/); if (cam) put("Caméra", `${cam[1]} MP`);
  const power = low.match(/(\d{1,5})\s?w\b/); if (power) put("Puissance", `${power[1]} W`);
  const cap = low.match(/(\d+(?:[.,]\d+)?)\s?(litres?|l|ml|kg)\b/); if (cap) put("Capacité", `${cap[1].replace(",", ".")} ${cap[2].startsWith("lit") ? "L" : cap[2]}`);
  const compat = text.match(/\bpour\s+((?:iphone|samsung|galaxy|tecno|infinix|itel|redmi|xiaomi|huawei|oppo|pixel|macbook|ipad)[^,;.|]{0,40})/i); if (compat) put("Compatibilité", compat[1]);
  if (/sans fil|bluetooth|wireless/.test(low)) put("Connectivité", /bluetooth/.test(low) ? "Bluetooth (sans fil)" : "Sans fil");
  const color = COLOR_WORDS.find((c) => new RegExp(`(^|[^a-zà-ÿ])${c}([^a-zà-ÿ]|$)`).test(low)); if (color) put("Couleur", color.charAt(0).toUpperCase() + color.slice(1));
  return out;
}

/** Titres personnalisés proposés au vendeur (mêmes mots-clés que le produit, ordre et formulation différents). */
function titleVariants(base: string, sub: string, condition: string): string[] {
  const clean = base.replace(/\s+[-–|]\s+/g, " ").replace(/[,;|]/g, " ").replace(/\s+/g, " ").trim();
  const words = clean.split(" ").filter(Boolean);
  if (words.length < 2) return [];
  const brand = words[0];
  const models = words.filter((w, i) => i > 0 && /[a-z]/i.test(w) && /\d/.test(w));
  const color = words.find((w) => COLOR_WORDS.includes(w.toLowerCase()));
  const feats = words.filter((w, i) => i > 0 && !models.includes(w) && w !== color);
  const f = feats.join(" ");
  const lf = f.replace(/^(\p{Lu})(?=\p{Ll})/u, (ch) => ch.toLocaleLowerCase("fr-FR"));
  const m = models.join(" ");
  const cond = condition === "occasion" ? "Occasion" : condition === "reconditionne" ? "Reconditionné" : "Neuf";
  const c = color ? ` ${color.toLowerCase()}` : "";
  const cap = (x: string) => x.replace(/\s+/g, " ").trim().replace(/^(\p{Ll})/u, (ch) => ch.toLocaleUpperCase("fr-FR")).slice(0, 120);
  const list = [
    `${f} ${brand} ${m}${c} – ${cond}`,
    `${brand} ${m} : ${lf}${c}${sub ? ` | ${sub}` : ""}`,
    `${sub ? `${sub} – ` : ""}${brand} ${lf} ${m}${c}, ${cond.toLowerCase()}`,
    `${cond} : ${f} ${brand}${m ? ` (${m})` : ""}${c}`,
  ].map(cap);
  const norm = (x: string) => x.toLowerCase().replace(/[^a-z0-9]+/g, "");
  return Array.from(new Set(list)).filter((x) => norm(x) !== norm(base));
}


// Example values adapted to each characteristic name (used as placeholders)
const SPEC_EXAMPLES: Record<string, string> = {
  "Marque": "Nike, Samsung, Apple…",
  "Modèle": "iPhone 15 Pro, Galaxy S24…",
  "Couleur": "Noir mat, Bleu, Rouge…",
  "Poids": "1.2 kg",
  "Dimensions": "20 × 15 × 5 cm",
  "Garantie": "12 mois",
  "Mémoire RAM": "8 Go",
  "RAM": "8 Go",
  "Stockage": "256 Go",
  "Capacité": "500 ml",
  "Processeur": "Intel Core i7, Snapdragon 8 Gen 3",
  "Écran": "6.7 pouces AMOLED 120 Hz",
  "Batterie": "5000 mAh",
  "Caméra": "50 MP + 12 MP + 10 MP",
  "Système d'exploitation": "Android 14, iOS 17",
  "OS": "Android 14",
  "Connectivité": "Wi-Fi 6, 5G, Bluetooth 5.3",
  "Réseau": "4G / 5G",
  "Carte graphique": "NVIDIA RTX 4060",
  "Autonomie": "10 heures",
  "Système": "Windows 11",
  "Puissance": "1200 W",
  "Consommation": "A+++",
  "Matière": "Coton, Cuir véritable…",
  "Coupe": "Slim, Regular, Oversize",
  "Saison": "Printemps / Été",
  "Entretien": "Lavage machine 30°C",
  "Pays d'origine": "Cameroun, France, Chine…",
  "Pointure": "36–46",
  "Type de semelle": "Caoutchouc antidérapant",
  "Type de peau": "Peau sèche, mixte, grasse",
  "Volume": "250 ml",
  "Ingrédients": "Aloe vera, Beurre de karité…",
  "Parfum": "Vanille, Fleur d'oranger",
  "Date de péremption": "12/2026",
  "Matériau": "Bois massif, Métal, Verre…",
  "Style": "Moderne, Vintage, Scandinave",
  "Compatible lave-vaisselle": "Oui / Non",
  "Conservation": "À l'abri de la lumière",
  "Origine": "Cameroun",
  "Pierre": "Diamant, Émeraude…",
  "Longueur": "45 cm",
  "Certification": "925 Silver, 18 carats",
  "Âge recommandé": "3–6 ans",
  "Sécurité": "Sans BPA, Norme CE",
  "Niveau": "Débutant, Intermédiaire, Pro",
  "Modèle compatible": "Toyota Corolla 2015–2020",
  "Année": "2020",
  "Référence": "REF-12345",
  "Utilisation": "Extérieur / Intérieur",
  "Durée": "1 heure",
  "Disponibilité": "Lun–Sam, 8h–18h",
  "Zone couverte": "Douala, Yaoundé",
};

/** prices : prix facultatif par valeur (ex. { "Noir": "15000" }) ; vide = prix de base du produit */
type Attr = { name: string; values: string[]; prices?: Record<string, string> };
type Spec = { name: string; value: string };
type Variant = { id: string; combo: Record<string, string>; price: string; stock: string; sku: string };
type BundleItem = { product_id?: string; name: string; qty: string };
type VFile = { name: string; url: string };
type VariantImageGroup = { id: string; label: string; color: string; images: string[] };


const fmtFCFA = (n: number | string) => {
  const v = Number(n || 0);
  if (!isFinite(v)) return "0";
  return new Intl.NumberFormat("fr-FR").format(Math.round(v));
};
/** Première lettre en majuscule (uniquement si c'est une lettre : « 8 Go » reste « 8 Go »). */
const capFirst = (v: string) => v.replace(/^(\s*)(\p{Ll})/u, (_m, sp: string, c: string) => sp + c.toLocaleUpperCase("fr-FR"));
const DESC_MIN = 150;
// description : jusqu'à 1 500 caractères pour tout dire du produit
const DESC_MAX = 1500;
/** texte réel de la description (sans balises ni espaces en trop) */
/** Description prise en compte une fois la frappe terminée (pas de recalcul à chaque lettre). */
function useDeferredDesc(text: string) {
  const [v, setV] = useState(text);
  useEffect(() => { const t = window.setTimeout(() => setV(text), 600); return () => window.clearTimeout(t); }, [text]);
  return v;
}
const descText = (html: string) => (html || "").replace(/<[^>]+>/g, " ").replace(/&nbsp;/g, " ").replace(/\s+/g, " ").trim();
const DRAFT_KEY = (id?: string) => `amashia-product-draft-${id || "new"}`;
/** étape du formulaire mémorisée par brouillon (reprise au même endroit après rechargement) */
const STEP_KEY = (id: string) => `amashia-product-step-${id}`;

function AddProductPage() {
  // Catégories, marques et attributs définis dans l'espace admin Amachia
  const { taxonomy, groups: SITE_CATEGORY_GROUPS, categories: SITE_CATEGORIES } = useTaxonomy();
  const ATTR_PRESETS: Record<string, { values: string[]; type: "text" | "color" | "size" }> = taxonomy?.attributes.length
    ? { ...Object.fromEntries(taxonomy.attributes.map((a) => [a.name, { values: a.values, type: a.kind }])), "Personnalisé": { values: [], type: "text" } }
    : DEFAULT_ATTR_PRESETS;
  const BRANDS = taxonomy?.brands.map((b) => b.name) ?? [];
  const navigate = useNavigate();
  const { id: editId, name: prefillName, ref: prefillRef } = useSearch({ from: "/dashboard/produits/ajouter" });
  const fileRef = useRef<HTMLInputElement>(null);
  const vfileRef = useRef<HTMLInputElement>(null);

  const [step, setStep] = useState(0);
  // sous-catégorie détectée depuis le titre (tant que le vendeur ne la choisit pas lui-même)
  const catManual = useRef(false);
  const [catAuto, setCatAuto] = useState(false);
  const [type, setType] = useState<ProductType>("simple");
  const [form, setForm] = useState({ name: "", category: "", price: "", compare_at_price: "", purchase_price: "", stock: "", description: "", sku: "", status: "active" });
  const [images, setImages] = useState<{ file?: File; preview: string; existing?: boolean }[]>([]);
  // produit de référence (même produit vendu par d'autres vendeurs), état et garantie
  const [refId, setRefId] = useState<string | null>(null);
  // « Non, c'est un autre produit » : seul ce refus explicite empêche le rattachement automatique
  const [refDeclined, setRefDeclined] = useState(false);
  const [condition, setCondition] = useState("neuf");
  const [warranty, setWarranty] = useState("0");
  // ajout depuis Insights : le titre de l'autre vendeur n'est PAS repris tel quel (titres personnalisés proposés)
  const fromInsights = !editId && !!prefillName;
  useEffect(() => {
    if (editId) return;
    if (prefillRef) setRefId(prefillRef);
  }, [editId, prefillRef]);
  // originalité : titre / description trop proches de la fiche d'un autre vendeur
  const [orig, setOrig] = useState<{ title_dup: { title: string } | null; desc_dup: { title: string } | null; desc_similarity?: number }>({ title_dup: null, desc_dup: null, desc_similarity: 0 });
  // couleurs : photos par couleur, ou seulement des pastilles de couleur
  const [colorMode, setColorMode] = useState<"photos" | "colors" | null>(null);
  const [colorAsk, setColorAsk] = useState(false);
  const [attrs, setAttrs] = useState<Attr[]>([]);
  const [specs, setSpecs] = useState<Spec[]>([]);
  const [newAttr, setNewAttr] = useState({ name: "", values: "" });
  const [customAttrName, setCustomAttrName] = useState("");
  const [valueDraft, setValueDraft] = useState("");
  const [variantImages, setVariantImages] = useState<VariantImageGroup[]>([]);
  // Couleurs choisies dans l'attribut « Couleur » : une zone de photos par couleur
  const colorValues = attrs.filter((a) => isColorAttr(a.name)).flatMap((a) => a.values);
  const colorKey = colorValues.join("|");
  useEffect(() => {
    setVariantImages((prev) => {
      const next = colorValues.map((v) => {
        const existing = prev.find((g) => g.label.toLowerCase() === v.toLowerCase());
        const css = colorParts(v).css;
        return existing ?? { id: crypto.randomUUID(), label: v, color: css.startsWith("#") ? css : "", images: [] };
      });
      const same = next.length === prev.length && next.every((g, i) => g === prev[i]);
      return same ? prev : next;
    });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [colorKey]);
  const [uploadingVI, setUploadingVI] = useState<string | null>(null);
  useEffect(() => { if (colorValues.length > 0 && colorMode === null) setColorAsk(true); }, [colorValues.length, colorMode]);



  const [variants, setVariants] = useState<Variant[]>([]);
  const [bundleItems, setBundleItems] = useState<BundleItem[]>([]);
  const [virtualFiles, setVirtualFiles] = useState<VFile[]>([]);
  const [uploadingVF, setUploadingVF] = useState(false);
  const [saving, setSaving] = useState(false);
  const [myProducts, setMyProducts] = useState<{ id: string; name: string; price: number }[]>([]);
  const [autoSavedAt, setAutoSavedAt] = useState<Date | null>(null);
  const [dbDraftId, setDbDraftId] = useState<string | null>(editId ?? null);
  // Verrous anti-doublon : identifiant du brouillon connu immédiatement, création
  // en cours, et blocage de l'enregistrement auto pendant la publication.
  const draftIdRef = useRef<string | null>(editId ?? null);
  const draftInsertRef = useRef<Promise<void> | null>(null);
  const finalSavingRef = useRef(false);
  // le produit est-il encore un brouillon ? (un brouillon n'est jamais publié par l'enregistrement auto)
  const isDraftRef = useRef(!editId);
  const imgUploadRef = useRef(false);
  // l'étape mémorisée n'est écrasée qu'une fois relue (sinon l'étape 1 effacerait la vraie)
  const stepReadyRef = useRef(!editId);
  const [aiOpen, setAiOpen] = useState(false);
  const [aiImgOpen, setAiImgOpen] = useState(false);
  // position du produit : facultative ; désactivée, le retrait se fait à l'adresse par défaut de la boutique
  const [loc, setLoc] = useState<{ on: boolean; lat: number | null; lng: number | null; acc: number | null; label: string; address: string; busy: boolean; err: string }>({ on: false, lat: null, lng: null, acc: null, label: "", address: "", busy: false, err: "" });
  const locate = () => {
    if (!("geolocation" in navigator)) { setLoc((l) => ({ ...l, err: "La localisation n'est pas disponible sur cet appareil." })); return; }
    setLoc((l) => ({ ...l, busy: true, err: "" }));
    let best: GeolocationPosition | null = null;
    const finish = () => { navigator.geolocation.clearWatch(id); window.clearTimeout(t); setLoc((l) => best ? { ...l, busy: false, lat: best.coords.latitude, lng: best.coords.longitude, acc: Math.round(best.coords.accuracy) } : { ...l, busy: false, err: "Position introuvable. Activez la localisation et réessayez." }); };
    // on garde la mesure la plus précise pendant quelques secondes (arrêt dès 30 m de précision)
    const id = navigator.geolocation.watchPosition((pos) => { if (!best || pos.coords.accuracy < best.coords.accuracy) best = pos; if (pos.coords.accuracy <= 30) finish(); },
      (e) => { navigator.geolocation.clearWatch(id); window.clearTimeout(t); setLoc((l) => ({ ...l, busy: false, err: e.code === 1 ? "Autorisez l'accès à votre position dans le navigateur." : "Position introuvable. Réessayez." })); },
      { enableHighAccuracy: true, maximumAge: 0, timeout: 20000 });
    const t = window.setTimeout(finish, 12000);
  };
  // génération d'images par IA : désactivée tant que l'admin ne l'a pas ouverte (aucune clé d'images branchée)
  const [aiImgEnabled, setAiImgEnabled] = useState(false);
  useEffect(() => { void supabase.rpc("ai_features" as never).then(({ data }) => setAiImgEnabled(!!(data as { image_generation?: boolean } | null)?.image_generation)); }, []);

  const set = (k: string, v: string) => setForm((f) => ({ ...f, [k]: v }));

  // Load existing for edit mode + load my products list (for bundle) + restore local draft
  useEffect(() => {
    (async () => {
      const { data: { user } } = await supabase.auth.getUser();
      if (!user) return;
      const { data: list } = await supabase.from("seller_products").select("id,name,price").eq("user_id", user.id).limit(100);
      setMyProducts((list as any) || []);
      if (editId) {
        const { data: p } = await supabase.from("seller_products").select("*").eq("id", editId).maybeSingle();
        if (p) {
          setType(((p as any).product_type || "simple") as ProductType);
          setForm({
            name: p.name || "", category: (catManual.current = !!p.category, p.category || ""), price: String(p.price ?? ""),
            compare_at_price: String((p as any).compare_at_price ?? ""),
            purchase_price: String((p as any).purchase_price ?? ""), stock: String(p.stock ?? ""),
            description: p.description || "", sku: p.sku || "", status: p.status === "draft" ? "active" : (p.status || "active"),
          });
          setImages(((p.images as string[]) || []).map((u: string) => ({ preview: u, existing: true })));
          setAttrs(((p as any).attributes as Attr[]) || []);
          if ((p as any).pickup_custom && (p as any).pickup_lat != null) setLoc((l) => ({ ...l, on: true, lat: (p as any).pickup_lat, lng: (p as any).pickup_lng, acc: (p as any).pickup_accuracy ?? null, label: (p as any).pickup_label || "", address: (p as any).pickup_address || "" }));
          setRefId((p as any).ref_id ?? null); setCondition((p as any).condition || "neuf"); setWarranty(String((p as any).warranty_months ?? 0));
          setSpecs(((p as any).specifications as Spec[]) || []);
          setBundleItems(((p as any).bundle_items as BundleItem[]) || []);
          setVirtualFiles(((p as any).virtual_files as VFile[]) || []);
          setVariantImages(((p as any).variant_images as VariantImageGroup[]) || []);
          setColorMode((((p as any).variant_images as VariantImageGroup[]) || []).some((g) => g.images?.length) ? "photos" : ((p as any).attributes as Attr[] || []).some((a) => isColorAttr(a.name)) ? "colors" : null);
          isDraftRef.current = p.status === "draft";
          // reprise à l'étape où le vendeur s'était arrêté
          try { const st = Number(localStorage.getItem(STEP_KEY(editId))); if (st > 0) setStep(st); } catch { /* ignore */ }
        }
        stepReadyRef.current = true;
      } else if (!prefillName) {
        // Nouveau produit : on reprend la saisie locale commencée avant le premier
        // enregistrement en ligne (titre encore trop court). Dès qu'un brouillon existe
        // en ligne, son identifiant est dans l'adresse et cette copie locale est effacée.
        try {
          const saved = JSON.parse(localStorage.getItem(DRAFT_KEY()) || "null");
          if (saved?.form) {
            setForm((f) => ({ ...f, ...saved.form })); if (saved.form?.category) catManual.current = true;
            if (saved.type) setType(saved.type);
            if (Array.isArray(saved.attrs)) setAttrs(saved.attrs);
            if (Array.isArray(saved.specs)) setSpecs(saved.specs);
            if (Array.isArray(saved.bundleItems)) setBundleItems(saved.bundleItems);
            if (typeof saved.step === "number") setStep(saved.step);
          }
        } catch { /* ignore */ }
      }
    })();
  }, [editId]);

  // Autosave draft to localStorage + DB (debounced) — persists as draft product
  // Only creates a DB draft once the name is meaningful (≥3 chars) to avoid ghost products.
  useEffect(() => {
    const t = setTimeout(async () => {
      try {
        const name = form.name.trim();
        const hasMeaningfulContent = name.length >= 3;
        const hasAnything = hasMeaningfulContent || !!form.description || !!form.price || attrs.length > 0 || specs.length > 0;
        if (!hasAnything && !editId && !draftIdRef.current) return;
        // copie locale tant qu'aucun brouillon n'existe en ligne
        if (!editId && !draftIdRef.current) localStorage.setItem(DRAFT_KEY(), JSON.stringify({ form, type, attrs, specs, bundleItems, step }));

        if (!hasMeaningfulContent && !draftIdRef.current) { setAutoSavedAt(new Date()); return; }
        const { data: { user } } = await supabase.auth.getUser();
        if (!user) return;

        // photos ajoutées depuis l'appareil : envoyées en ligne tout de suite pour ne pas être perdues
        const pending = images.filter((i) => i.file && !i.existing);
        if (pending.length && !imgUploadRef.current) {
          imgUploadRef.current = true;
          try {
            for (const img of pending) {
              const toSend = await compressImage(img.file!, 1600);
              const ext = toSend.name.split(".").pop() || "jpg";
              const path = `${user.id}/${Date.now()}-${Math.random().toString(36).slice(2)}.${ext}`;
              const { error: upErr } = await supabase.storage.from("product-images").upload(path, toSend, { cacheControl: "31536000", contentType: toSend.type || "image/jpeg" });
              if (upErr) continue;
              const url = supabase.storage.from("product-images").getPublicUrl(path).data.publicUrl;
              setImages((prev) => prev.map((x) => (x.preview === img.preview ? { preview: url, existing: true } : x)));
            }
          } finally { imgUploadRef.current = false; }
          return; // l'enregistrement repart automatiquement avec les nouvelles adresses
        }
        const existingImages = images.filter((i) => i.existing).map((i) => i.preview);
        const payload: any = {
          user_id: user.id,
          name,
          category: form.category || null,
          price: Math.max(0, Number(form.price) || 0),
          compare_at_price: Number(form.compare_at_price) > (Number(form.price) || 0) ? Number(form.compare_at_price) : null,
          purchase_price: form.purchase_price ? Math.max(0, Number(form.purchase_price)) : null,
          stock: Math.max(0, parseInt(form.stock || "0", 10) || 0),
          description: form.description || null,
          // SKU : généré et figé par la base, jamais envoyé par le formulaire
          product_type: type,
          images: existingImages,
          attributes: attrs as any,
          specifications: specs as any,
          bundle_items: bundleItems as any,
          variant_images: variantImages as any,
          // un brouillon reste un brouillon : seule la publication le met en ligne
          status: isDraftRef.current ? "draft" : form.status,
        };
        if (finalSavingRef.current) return;
        if (draftInsertRef.current) await draftInsertRef.current; // une création est déjà en cours
        if (finalSavingRef.current) return;
        if (draftIdRef.current) {
          await supabase.from("seller_products").update(payload).eq("id", draftIdRef.current);
        } else {
          draftInsertRef.current = (async () => {
            const { data: created } = await supabase.from("seller_products").insert(payload).select("id, sku").maybeSingle();
            if (created?.sku) setForm((f) => ({ ...f, sku: created.sku as string }));
            if (created?.id) {
              draftIdRef.current = created.id;
              setDbDraftId(created.id);
              // l'adresse de la page pointe désormais sur ce brouillon : un rechargement le rouvre
              try {
                const u = new URL(window.location.href);
                u.searchParams.set("id", created.id);
                window.history.replaceState(window.history.state, "", u.toString());
                localStorage.removeItem(DRAFT_KEY());
                localStorage.setItem(STEP_KEY(created.id), String(step));
              } catch { /* ignore */ }
            }
          })();
          try { await draftInsertRef.current; } finally { draftInsertRef.current = null; }
        }
        setAutoSavedAt(new Date());
      } catch { /* ignore */ }
    }, 2000);
    return () => clearTimeout(t);
  }, [form, type, attrs, specs, bundleItems, images, variantImages, editId, dbDraftId, step]);

  // étape courante mémorisée pour ce brouillon / ce produit
  useEffect(() => {
    const id = editId || draftIdRef.current;
    if (!id || !stepReadyRef.current) return;
    try { localStorage.setItem(STEP_KEY(id), String(step)); } catch { /* ignore */ }
  }, [step, editId, dbDraftId]);


  // chaque étape commence en haut de la page
  const firstStepRender = useRef(true);
  useEffect(() => { if (firstStepRender.current) { firstStepRender.current = false; return; } window.scrollTo({ top: 0, behavior: "smooth" }); }, [step]);

  // Catégorie (rubrique de la base) choisie par le vendeur ; retrouvée depuis la sous-catégorie enregistrée
  const [parentCat, setParentCat] = useState("");
  useEffect(() => {
    if (!form.category) return;
    const g = SITE_CATEGORY_GROUPS.find((x) => x.categories.includes(form.category));
    if (g && g.group !== parentCat) setParentCat(g.group);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [form.category, SITE_CATEGORY_GROUPS.length]);
  const subOptions = SITE_CATEGORY_GROUPS.find((g) => g.group === parentCat)?.categories ?? [];

  // Détection automatique dynamique, d'après le titre et uniquement avec les catégories / sous-catégories de la base.
  // À chaque nouveau titre (effacé puis réécrit, ou modifié), la catégorie et la sous-catégorie sont recalculées.
  const parentManual = useRef(false);
  const [parentAuto, setParentAuto] = useState(false);
  const [catNoMatch, setCatNoMatch] = useState(false);
  const catKey = SITE_CATEGORIES.join("|");
  const detectTitle = form.name.trim() || (fromInsights ? (prefillName ?? "").trim() : "");
  // la description compte aussi (ex. téléphones basiques : « clavier », « radio FM »… rarement dans le titre)
  const detectDesc = useDeferredDesc(descText(form.description));
  const expected = useMemo(() => {
    const title = detectTitle;
    if (title.length < 3 || !SITE_CATEGORIES.length) return null;
    const g = detectSubcategoryFull(title, detectDesc, SITE_CATEGORIES);
    const grp = g ? SITE_CATEGORY_GROUPS.find((x) => x.categories.includes(g.sub)) : undefined;
    return g && grp ? { group: grp.group, sub: g.sub } : null;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [detectTitle, detectDesc, catKey]);
  // description modifiée : la catégorie suit tant que le vendeur ne l'a pas choisie lui-même
  const lastDesc = useRef(detectDesc);
  useEffect(() => {
    if (lastDesc.current === detectDesc) return;
    lastDesc.current = detectDesc;
    if (!expected || catManual.current || parentManual.current || expected.sub === form.category) return;
    if (lastTitle.current === null && form.category) return; // produit existant pas encore modifié
    if (expected.group !== parentCat) setParentCat(expected.group);
    setForm((f) => ({ ...f, category: expected.sub })); setParentAuto(true); setCatAuto(true); setCatNoMatch(false);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [detectDesc, expected?.sub]);
  const lastTitle = useRef<string | null>(null);
  useEffect(() => {
    const title = detectTitle;
    const t = window.setTimeout(() => {
      if (!SITE_CATEGORIES.length) return;
      const first = lastTitle.current === null;
      if (title === (lastTitle.current ?? "")) return;
      lastTitle.current = title;
      // produit déjà classé qu'on ouvre en modification : on garde son classement tant que le titre ne change pas
      if (first && form.category) return;
      if (!title) { setCatNoMatch(false); return; }
      setCatNoMatch(!expected);
      if (!expected) return;
      parentManual.current = false; catManual.current = false;
      if (expected.group !== parentCat) setParentCat(expected.group);
      if (expected.sub !== form.category) setForm((f) => ({ ...f, category: expected.sub }));
      setParentAuto(true); setCatAuto(true);
    }, 350);
    return () => window.clearTimeout(t);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [detectTitle, catKey, expected?.sub]);

  // Choix du vendeur incompatible avec le titre : bloqué, avec la bonne catégorie / sous-catégorie à utiliser
  const catMismatch = (() => {
    if (!expected) return false;
    if (form.category) return form.category !== expected.sub && !detectSubcategoryFull(form.name, detectDesc, [form.category]);
    return !!parentCat && parentCat !== expected.group;
  })();
  const applyExpected = () => {
    if (!expected) return;
    parentManual.current = false; catManual.current = false;
    setParentCat(expected.group); setForm((f) => ({ ...f, category: expected.sub })); setParentAuto(true); setCatAuto(true);
  };

  // Specs presets when category changes
  const autoSpecsSig = useRef<string>("");
  function buildSpecs(): Spec[] {
    const names = specsForProduct(form.name, form.category, form.description);
    const vals = extractSpecValues(form.name, form.description, names, BRANDS);
    return names.map((name) => ({ name, value: vals[name] ?? "" }));
  }
  function suggestSpecs(silent = false) {
    const auto = buildSpecs();
    setSpecs((prev) => {
      const byName = new Map(prev.filter((s) => s.name).map((s) => [s.name.toLowerCase(), s]));
      const merged = prev.filter((s) => s.name || s.value).map((s) => (!s.value && auto.find((a) => a.name.toLowerCase() === s.name.toLowerCase())?.value ? { ...s, value: auto.find((a) => a.name.toLowerCase() === s.name.toLowerCase())!.value } : s));
      const additions = auto.filter((a) => !byName.has(a.name.toLowerCase()));
      const next = [...merged, ...additions];
      autoSpecsSig.current = JSON.stringify(next);
      return next;
    });
    if (!silent) toast.success("Caractéristiques adaptées au produit");
  }
  // Détection dynamique : tant que le vendeur n'a pas modifié les caractéristiques proposées, elles suivent le titre,
  // la description et la catégorie (valeurs prises uniquement dans le texte saisi, jamais inventées).
  useEffect(() => {
    if (form.name.trim().length < 3) return;
    const t = window.setTimeout(() => {
      setSpecs((prev) => {
        const untouched = prev.length === 0 || JSON.stringify(prev) === autoSpecsSig.current;
        if (!untouched) return prev;
        const next = buildSpecs();
        autoSpecsSig.current = JSON.stringify(next);
        return next;
      });
    }, 700);
    return () => window.clearTimeout(t);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [form.name, form.description, form.category]);

  // Originalité (titre / description) vérifiée en direct contre les fiches des autres vendeurs
  useEffect(() => {
    const t = window.setTimeout(async () => {
      if (form.name.trim().length < 8 && descText(form.description).length < 60) { setOrig({ title_dup: null, desc_dup: null, desc_similarity: 0 }); return; }
      const { data } = await (supabase as any).rpc("seller_check_originality", { _title: form.name, _description: form.description || null, _product: null });
      if (data) setOrig(data);
    }, 600);
    return () => window.clearTimeout(t);
  }, [form.name, form.description]);


  function addImages(files: FileList | null) {
    if (!files) return;
    const ok = Array.from(files).filter((f) => { if (f.size <= MAX_IMAGE_BYTES) return true; toast.error(tooHeavyMessage(f.name)); return false; });
    const items = ok.slice(0, 5).map((file) => ({ file, preview: URL.createObjectURL(file) }));
    setImages((prev) => [...prev, ...items].slice(0, 8));
  }

  async function addVirtualFile(files: FileList | null) {
    if (!files || !files[0]) return;
    const f = files[0];
    if (f.size > 50 * 1024 * 1024) return toast.error("Fichier trop volumineux (50 Mo max)");
    setUploadingVF(true);
    try {
      const { data: { user } } = await supabase.auth.getUser();
      if (!user) throw new Error("Connectez-vous");
      const path = `${user.id}/virtual-${Date.now()}-${f.name}`;
      const { error } = await supabase.storage.from("product-images").upload(path, f, { upsert: true });
      if (error) throw error;
      const { data: pub } = supabase.storage.from("product-images").getPublicUrl(path);
      setVirtualFiles([...virtualFiles, { name: f.name, url: pub.publicUrl }]);
      toast.success("Fichier ajouté");
    } catch (e: any) {
      const m = String(e?.message ?? "");
      if (/PLAGIAT/.test(m)) { setStep(1); toast.error(m.replace(/^.*?PLAGIAT:\s*/, "")); return; }
      toast.error(m);
    } finally {
      setUploadingVF(false);
    }
  }


  // Reçoit une COPIE des fichiers : le champ est vidé juste après la sélection,
  // ce qui viderait aussi la liste d'origine avant l'envoi.
  async function addVariantImages(groupId: string, files: File[]) {
    if (!files.length) return;
    setUploadingVI(groupId);
    try {
      const { data: { user } } = await supabase.auth.getUser();
      if (!user) throw new Error("Connectez-vous");
      const urls: string[] = [];
      for (const f of files.slice(0, 6)) {
        if (!f.type.startsWith("image/")) continue;
        if (f.size > MAX_IMAGE_BYTES) { toast.error(tooHeavyMessage(f.name)); continue; }
        const small = await compressImage(f, 1600);
        const ext = small.name.split(".").pop() || "jpg";
        const path = `${user.id}/variant-${groupId}-${Date.now()}-${Math.random().toString(36).slice(2)}.${ext}`;
        const { error } = await supabase.storage.from("product-images").upload(path, small, { cacheControl: "31536000", contentType: small.type || "image/jpeg" });
        if (error) throw error;
        const { data: pub } = supabase.storage.from("product-images").getPublicUrl(path);
        urls.push(pub.publicUrl);
      }
      if (!urls.length) return;
      setVariantImages((prev) => prev.map((g) => (g.id === groupId ? { ...g, images: [...g.images, ...urls].slice(0, 8) } : g)));
      toast.success(`${urls.length} image(s) ajoutée(s)`);
    } catch (e: any) {
      toast.error(e.message || "Échec de l'envoi");
    } finally {
      setUploadingVI(null);
    }
  }


  function addAttr() {
    const name = (newAttr.name === "Personnalisé" ? customAttrName.trim() : newAttr.name).trim();
    const values = newAttr.values.split(",").map((s) => s.trim()).filter(Boolean);
    if (!name) return toast.error("Donnez un nom à l'attribut");
    if (!values.length) return toast.error("Ajoutez au moins une valeur");
    setAttrs((prev) => {
      const i = prev.findIndex((a) => a.name.toLowerCase() === name.toLowerCase());
      if (i >= 0) {
        const merged = Array.from(new Set([...prev[i]!.values, ...values]));
        return prev.map((a, j) => (j === i ? { ...a, name, values: merged } : a));
      }
      return [...prev, { name, values }];
    });
    setNewAttr({ name: "", values: "" });
    setCustomAttrName("");
    toast.success(`Attribut « ${name} » ajouté`);
  }

  function generateVariants() {
    if (attrs.length === 0) return;
    const combos: Record<string, string>[] = [{}];
    for (const a of attrs) {
      const next: Record<string, string>[] = [];
      for (const c of combos) for (const v of a.values) next.push({ ...c, [a.name]: v });
      combos.splice(0, combos.length, ...next);
    }
    setVariants(combos.map((c) => ({ id: crypto.randomUUID(), combo: c, price: form.price, stock: "0", sku: "" })));
    toast.success(`${combos.length} variantes générées`);
  }

  // Propose technical specs adapted to the product title when entering the Attributs step
  useEffect(() => {
    if (step === 3 && form.name.trim().length >= 3 && specs.length === 0) suggestSpecs(true);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [step, form.name]);

  const priceNum = Math.max(0, Number(form.price) || 0);

  const costNum = Math.max(0, Number(form.purchase_price) || 0);
  const compareNum = Math.max(0, Number(form.compare_at_price) || 0);
  const profit = Math.max(0, priceNum - costNum);
  const margin = priceNum > 0 ? ((profit / priceNum) * 100).toFixed(1) : "0";
  // le prix normal (barré) doit être strictement supérieur au prix de vente
  const compareError = form.compare_at_price !== "" && compareNum > 0 && priceNum > 0 && compareNum <= priceNum
    ? `Le prix normal doit être supérieur au prix de vente (${fmtFCFA(priceNum)} FCFA). Laissez-le vide s'il n'y a pas de réduction.`
    : null;
  const charm = charmPrice(priceNum);

  // conseil « prix psychologique » montré en arrivant à l'étape Prix
  const [priceTip, setPriceTip] = useState(false);
  const priceTipShown = useRef(false);
  useEffect(() => {
    if (step !== 4 || priceTipShown.current) return;
    priceTipShown.current = true;
    try { if (localStorage.getItem("amashia-price-tip-off") === "1") return; } catch { /* ignore */ }
    setPriceTip(true);
  }, [step]);

  async function submit(asDraft = false) {
    if (!form.name || !form.price) return toast.error("Nom et prix requis");
    if (!form.category) { setStep(1); return toast.error("Choisissez la catégorie du produit (étape Infos)."); }
    if (catMismatch && expected) { setStep(1); return toast.error(`Catégorie incorrecte pour ce produit. Choisissez : ${expected.group} › ${expected.sub}`); }
    if (compareError) { setStep(4); return toast.error("Le prix normal ne peut pas être inférieur ou égal au prix de vente."); }
    if (!asDraft && descText(form.description).length < DESC_MIN) { setStep(1); return toast.error(`La description doit contenir au moins ${DESC_MIN} caractères (${descText(form.description).length} pour l'instant).`); }
    if (!asDraft && !images.length) { setStep(2); return toast.error("Ajoutez au moins une photo du produit."); }
    if (!asDraft && orig.title_dup) { setStep(1); return toast.error("Ce titre est presque identique à celui d'un autre vendeur : personnalisez-le."); }
    if (!asDraft && descText(form.description).length > DESC_MAX) { setStep(1); return toast.error(`La description ne peut pas dépasser ${DESC_MAX} caractères (${descText(form.description).length} pour l'instant).`); }
    if (!asDraft && orig.desc_dup) { setStep(1); return toast.error("Cette description est presque identique à celle d'un autre vendeur : rédigez la vôtre."); }
    if (finalSavingRef.current) return; // double-clic sur « Publier »
    finalSavingRef.current = true;
    setSaving(true);
    try {
      const { data: { user } } = await supabase.auth.getUser();
      if (!user) throw new Error("Connectez-vous");

      const urls: string[] = [];
      for (const img of images) {
        if (img.existing) { urls.push(img.preview); continue; }
        if (!img.file) continue;
        const toSend = await compressImage(img.file, 1600);
        const ext = toSend.name.split(".").pop() || "jpg";
        const path = `${user.id}/${Date.now()}-${Math.random().toString(36).slice(2)}.${ext}`;
        const { error: upErr } = await supabase.storage.from("product-images").upload(path, toSend, { cacheControl: "31536000", contentType: toSend.type || "image/jpeg" });
        if (!upErr) {
          const { data } = supabase.storage.from("product-images").getPublicUrl(path);
          urls.push(data.publicUrl);
        }
      }

      const payload: any = {
        user_id: user.id, name: form.name, description: form.description || null,
        price: priceNum, compare_at_price: form.compare_at_price ? Number(form.compare_at_price) : null,
        purchase_price: costNum, stock: Number(form.stock || 0),
        category: form.category || null,
        // « Publier sur Amachia » met le produit en ligne directement
        status: asDraft ? "draft" : "active", images: urls,
        product_type: type, attributes: attrs, specifications: specs.filter((s) => s.name && s.value),
        bundle_items: bundleItems, virtual_files: virtualFiles, variant_images: variantImages,
        ref_id: refId, ref_declined: refDeclined, condition, warranty_months: Math.max(0, parseInt(warranty || "0", 10) || 0),
        pickup_custom: loc.on && loc.lat != null && loc.lng != null,
        pickup_lat: loc.on ? loc.lat : null, pickup_lng: loc.on ? loc.lng : null, pickup_accuracy: loc.on ? loc.acc : null,
        pickup_label: loc.on ? loc.label.trim().slice(0, 80) || null : null, pickup_address: loc.on ? loc.address.trim().slice(0, 200) || null : null,
        pickup_updated_at: loc.on ? new Date().toISOString() : null,
      };

      // Le brouillon enregistré automatiquement pendant la saisie devient le
      // produit final (au lieu de créer un second produit en double).
      // attend la fin d'une éventuelle création de brouillon en cours, puis met à jour ce brouillon
      if (draftInsertRef.current) await draftInsertRef.current;
      const targetId = editId || draftIdRef.current || dbDraftId;
      if (targetId) {
        const { error } = await supabase.from("seller_products").update(payload).eq("id", targetId);
        if (error) throw error;
        toast.success(asDraft ? "Brouillon enregistré" : "Produit publié sur Amachia !");
      } else {
        const { error } = await supabase.from("seller_products").insert(payload);
        if (error) throw error;
        toast.success(asDraft ? "Brouillon enregistré" : "Produit publié sur Amachia !");
      }
      try { localStorage.removeItem(DRAFT_KEY()); } catch { /* ignore */ }
      // retour automatique à « Mes produits » (rechargement complet en secours)
      const draftId = editId || draftIdRef.current;
      if (draftId) { try { localStorage.removeItem(STEP_KEY(draftId)); } catch { /* ignore */ } }
      try { await navigate({ to: "/dashboard/produits", replace: true }); } catch { /* repli ci-dessous */ }
      if (!window.location.pathname.endsWith("/dashboard/produits")) window.location.assign("/dashboard/produits");
    } catch (e: any) {
      toast.error(e.message);
    } finally {
      finalSavingRef.current = false;
      setSaving(false);
    }
  }

  const canNext = () => {
    if (step === 1) return !!form.name && !!form.category && !catMismatch && descText(form.description).length >= DESC_MIN && descText(form.description).length <= DESC_MAX && !orig.title_dup && !orig.desc_dup;
    if (step === 2) return images.length > 0;
    if (step === 4) return !!form.price && !compareError;
    return true;
  };

  return (
    <DashboardLayout title={editId ? "Modifier le produit" : "Ajouter un produit"} subtitle="Création en plusieurs étapes">
      {priceTip && <PriceTipModal price={priceNum} onApply={(v) => set("price", String(v))} onClose={() => setPriceTip(false)} />}
      <div className="flex items-center justify-between mb-6 gap-3 flex-wrap">
        <Link to="/dashboard/produits" className="inline-flex items-center gap-2 text-sm text-muted-foreground hover:text-primary"><ArrowLeft size={16} /> Retour</Link>
        <div className="flex items-center gap-2 text-xs">
          {autoSavedAt ? (
            <span className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-full bg-emerald-500/10 text-emerald-400 font-semibold"><Check size={12} /> {editId && !isDraftRef.current ? "Modifications enregistrées" : "Brouillon enregistré"} · {autoSavedAt.toLocaleTimeString("fr-FR", { hour: "2-digit", minute: "2-digit" })}</span>
          ) : (
            <span className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-full bg-secondary text-muted-foreground">Sauvegarde automatique activée</span>
          )}
          {(!editId || isDraftRef.current) && (
            <button
              type="button"
              onClick={async () => {
                if (!(await askConfirm({ title: "Commencer un nouveau produit ?", message: "Ce brouillon reste disponible dans vos produits (statut Brouillon).", confirmLabel: "Nouveau produit" }))) return;
                try { localStorage.removeItem(DRAFT_KEY()); } catch { /* ignore */ }
                window.location.href = "/dashboard/produits/ajouter";
              }}
              className="px-3 py-1.5 rounded-full bg-secondary hover:bg-secondary/70 text-muted-foreground"
            >Nouveau</button>
          )}
        </div>
      </div>

      <div className="bg-card border border-border rounded-2xl p-4 mb-6 overflow-x-auto">
        <div className="flex items-center gap-2 min-w-max">
          {STEPS.map((s, i) => (
            <div key={s} className="flex items-center gap-2">
              <button onClick={() => setStep(i)} className={`flex items-center gap-2 px-3 py-1.5 rounded-full text-xs font-semibold ${i === step ? "bg-gradient-primary text-black" : i < step ? "bg-emerald-500/20 text-emerald-400" : "bg-secondary text-muted-foreground"}`}>
                {i < step ? <Check size={12} /> : <span className="w-4 h-4 grid place-items-center rounded-full bg-white/20 text-[10px]">{i + 1}</span>}
                {s}
              </button>
              {i < STEPS.length - 1 && <span className="text-muted-foreground">›</span>}
            </div>
          ))}
        </div>
      </div>

      <div className="grid lg:grid-cols-3 gap-6">
        <div className="lg:col-span-2 space-y-6">
          {step === 0 && (
            <div className="bg-card border border-border rounded-2xl p-6">
              <h3 className="font-bold mb-4">Choisissez le type de produit</h3>
              <div className="grid sm:grid-cols-2 gap-3">
                {TYPES.map((t) => {
                  const Icon = t.icon; const active = type === t.id;
                  return (
                    <button key={t.id} onClick={() => setType(t.id as ProductType)} className={`p-4 rounded-2xl border text-left transition ${active ? "border-primary bg-primary/10" : "border-border hover:border-primary/50"}`}>
                      <div className={`w-11 h-11 rounded-xl grid place-items-center mb-3 ${active ? "bg-gradient-primary text-black" : "bg-secondary"}`}><Icon size={20} /></div>
                      <p className="font-bold">{t.label}</p>
                      <p className="text-xs text-muted-foreground mt-1">{t.desc}</p>
                    </button>
                  );
                })}
              </div>
            </div>
          )}

          {step === 1 && (
            <div className="bg-card border border-border rounded-2xl p-6 space-y-4">
              <div className="flex items-center justify-between gap-3 flex-wrap">
                <h3 className="font-bold">Informations générales</h3>
                <button
                  type="button"
                  onClick={() => setAiOpen(true)}
                  className="inline-flex items-center gap-2 px-4 py-2 rounded-full bg-gradient-primary text-black text-xs font-bold shadow-elegant hover:opacity-90"
                  title="Générer une fiche SEO optimisée par l'agent IA Amachia"
                >
                  <Sparkles size={14} /> Générer avec l'IA
                </button>
              </div>
              <p className="text-xs text-muted-foreground -mt-2">L'agent SEO génère titre, description à puces, mots-clés, meta et score de conversion.</p>
              {fromInsights && (
                <div className="rounded-xl border border-primary/30 bg-primary/5 p-3">
                  <p className="text-sm font-semibold">Choisissez un titre personnalisé</p>
                  <p className="mb-2 text-xs text-muted-foreground">Pour éviter le plagiat, le titre d'un autre vendeur n'est pas repris. Voici des titres avec les mêmes mots-clés, formulés autrement : choisissez-en un puis adaptez-le, ou générez titre et description uniques avec l'IA.</p>
                  <div className="flex flex-col gap-1.5">
                    {titleVariants(prefillName ?? "", expected?.sub ?? form.category ?? "", condition).map((t) => (
                      <button key={t} type="button" onClick={() => set("name", t)} className={`rounded-lg border px-3 py-2 text-left text-sm transition ${form.name === t ? "border-primary bg-primary/15 font-semibold" : "border-border hover:border-primary"}`}>{t}</button>
                    ))}
                  </div>
                  <button type="button" onClick={() => setAiOpen(true)} className="mt-2 inline-flex items-center gap-1.5 text-xs font-bold text-primary"><Sparkles size={13} />Titre et description uniques avec l'IA</button>
                </div>
              )}
              <div><label className="block text-sm mb-2">Nom du produit *</label><input value={form.name} onChange={(e) => set("name", e.target.value)} placeholder={fromInsights ? "Choisissez un titre ci-dessus ou écrivez le vôtre" : undefined} className={`${inp} ${orig.title_dup ? "border-destructive" : ""}`} />
                {orig.title_dup && <p className="mt-1.5 text-xs font-semibold text-destructive">Titre presque identique à celui d'un autre vendeur (« {orig.title_dup.title.slice(0, 70)} »). Personnalisez-le : ordre des mots, caractéristiques, couleur, état…</p>}
              </div>
              <RefMatch title={form.name} imageUrl={images.find((i) => i.existing && /^https:\/\//.test(i.preview))?.preview} value={refId} onChange={(v) => { setRefId(v); if (v) setRefDeclined(false); }} declined={refDeclined} onDecline={() => { setRefId(null); setRefDeclined(true); }} />
              <div className="grid grid-cols-2 gap-3">
                <div><label className="block text-sm mb-2">État</label>
                  <select value={condition} onChange={(e) => setCondition(e.target.value)} className={inp}>
                    <option value="neuf">Neuf</option><option value="reconditionne">Reconditionné</option><option value="occasion">Occasion</option>
                  </select></div>
                <div><label className="block text-sm mb-2">Garantie (mois)</label><input inputMode="numeric" value={warranty} onChange={(e) => setWarranty(e.target.value.replace(/\D/g, "").slice(0, 3))} className={inp} /></div>
              </div>
              <div>
                <label className="block text-sm mb-2">Description * <span className="text-xs font-normal text-muted-foreground">(de {DESC_MIN} à {DESC_MAX} caractères)</span></label>
                <RichTextEditor value={form.description} onChange={(v) => set("description", v)} placeholder="Décrivez votre produit... utilisez la barre pour formater, ajouter des listes, titres, etc." />
                {(() => {
                  const n = descText(form.description).length; const sim = orig.desc_similarity ?? 0;
                  return (
                    <div className="mt-1.5 flex flex-wrap items-center justify-between gap-2 text-xs font-semibold">
                      <span className={n > DESC_MAX ? "text-destructive" : n >= DESC_MIN ? "text-emerald-500" : "text-muted-foreground"}>{n} / {DESC_MAX} caractères{n < DESC_MIN ? ` · minimum ${DESC_MIN}` : n > DESC_MAX ? " · trop long" : " ✓"}</span>
                      {n >= 60 && (
                        // taux de ressemblance avec les descriptions des autres vendeurs (refus au-delà de 75 %)
                        <span className={`rounded-full px-2 py-0.5 ${sim > 75 ? "bg-destructive/15 text-destructive" : sim >= 50 ? "bg-amber-500/15 text-amber-600" : "bg-emerald-500/15 text-emerald-600"}`}>
                          Ressemblance avec un autre vendeur : {sim} %{sim > 75 ? " · refusée" : sim >= 50 ? " · personnalisez-la" : " · originale"}
                        </span>
                      )}
                    </div>
                  );
                })()}
                {orig.desc_dup && <p className="mt-1 rounded-lg bg-destructive/10 p-2 text-xs font-semibold text-destructive">⚠️ Description refusée : elle ressemble à {orig.desc_similarity ?? 76} % à celle d'un autre vendeur (« {orig.desc_dup.title.slice(0, 60)} »). Chaque vendeur doit avoir sa propre description : rédigez la vôtre avec vos mots (75 % maximum).</p>}
              </div>
              <div className="grid md:grid-cols-2 gap-4">
                <div><label className="block text-sm mb-2">Catégorie *</label>
                  <Select value={parentCat} title="Catégorie du produit" onChange={(e) => {
                    const v = e.target.value; setParentCat(v); parentManual.current = !!v; setParentAuto(false); catManual.current = false; setCatAuto(false); setCatNoMatch(false);
                    const subs = SITE_CATEGORY_GROUPS.find((g) => g.group === v)?.categories ?? [];
                    if (!subs.includes(form.category)) set("category", "");
                  }} className={`${inp} ${parentAuto ? "border-primary ring-2 ring-primary/25" : ""}`}>
                    <option value="">Choisir la catégorie</option>
                    {SITE_CATEGORY_GROUPS.map((g) => <option key={g.group} value={g.group}>{g.group}</option>)}
                  </Select>
                  {parentAuto && parentCat
                    ? <p className="mt-1.5 inline-flex items-center gap-1.5 rounded-full bg-primary/12 px-2.5 py-1 text-[11px] font-semibold text-primary">✨ Catégorie détectée d'après le titre — modifiable</p>
                    : <p className="mt-1 text-[11px] text-muted-foreground">Pas sûr ? Écrivez le titre du produit : la catégorie et la sous-catégorie sont détectées automatiquement.</p>}
                </div>
                <div><label className="block text-sm mb-2">Sous-catégorie *</label>
                  <Select value={form.category} title={parentCat ? `Sous-catégorie · ${parentCat}` : "Sous-catégorie"} disabled={!parentCat} onChange={(e) => { catManual.current = true; setCatAuto(false); set("category", e.target.value); }} className={`${inp} ${catAuto ? "border-primary ring-2 ring-primary/25" : ""}`}>
                    <option value="">{parentCat ? "Choisir la sous-catégorie" : "Choisissez d'abord la catégorie"}</option>
                    {subOptions.map((c) => <option key={c} value={c}>{c}</option>)}
                    {form.category && !subOptions.includes(form.category) && <option value={form.category}>{form.category}</option>}
                  </Select>
                  {catAuto && form.category && <p className="mt-1.5 inline-flex items-center gap-1.5 rounded-full bg-primary/12 px-2.5 py-1 text-[11px] font-semibold text-primary">✨ Détectée d'après le titre — modifiable</p>}
                  {!form.category && catNoMatch && <p className="mt-1 text-[11px] text-amber-400">{parentCat ? `Aucune sous-catégorie de « ${parentCat} » ne correspond au titre : choisissez-la dans la liste.` : "Titre non reconnu : choisissez la catégorie dans la liste."}</p>}
                  {form.category && !catMismatch && <p className="mt-1 text-[11px] text-muted-foreground">Publié sur Amachia dans : <b className="text-foreground">{parentCat || "—"} › {form.category}</b></p>}
                </div>
                {catMismatch && expected && (
                  <div role="alert" className="md:col-span-2 flex flex-wrap items-center gap-3 rounded-xl border border-red-500/50 bg-red-500/10 p-3">
                    <div className="min-w-0 flex-1 text-sm">
                      <p className="font-bold text-red-400">Catégorie incorrecte : impossible de continuer</p>
                      <p className="mt-0.5 text-foreground/90">« {form.name.trim()} » ne correspond pas à {form.category ? <b>{parentCat} › {form.category}</b> : <b>{parentCat}</b>}. La catégorie qui correspond à ce produit est : <b className="text-primary">{expected.group} › {expected.sub}</b>.</p>
                    </div>
                    <button type="button" onClick={applyExpected} className="shrink-0 rounded-full bg-primary px-4 py-2 text-xs font-bold text-black">Utiliser {expected.group} › {expected.sub}</button>
                  </div>
                )}
                <div className="md:col-span-2">
                  <p className="mb-2 text-sm">SKU (code-barres) <span className="text-xs text-muted-foreground">— généré automatiquement</span></p>
                  {/* non modifiable : le livreur scanne ce code chez vous pour vérifier qu'il récupère le bon produit */}
                  <div aria-readonly="true" className="pointer-events-none flex select-none items-center gap-4 rounded-xl border border-dashed border-border bg-secondary/40 p-3">
                    {form.sku ? <Barcode code={form.sku} className="h-16 w-44 shrink-0 rounded bg-white p-1" /> : <div className="grid h-16 w-44 shrink-0 place-items-center rounded bg-white/5 text-[11px] text-muted-foreground">En cours de création…</div>}
                    <p className="text-xs text-muted-foreground">{form.sku ? <>Le livreur Amachia scanne ce code-barres chez vous avant d'emporter le colis : collez l'étiquette (Commandes › détail) sur l'emballage.</> : <>Le code-barres est créé automatiquement dès le premier enregistrement du produit.</>}</p>
                  </div>
                </div>
              </div>
            </div>
          )}

          {step === 2 && (
            <div className="space-y-4">
              <div className="bg-card border border-border rounded-2xl p-6">
                <h3 className="font-bold mb-1">Images du produit</h3>
                <p className="text-xs text-muted-foreground mb-4">La 1ʳᵉ image sert d'image principale. Utilisez les flèches pour réorganiser.</p>
                {images.length > 0 && (
                  <div className="grid grid-cols-3 md:grid-cols-4 gap-3 mb-4">
                    {images.map((img, i) => (
                      <div key={i} className="relative group border border-border rounded-xl overflow-hidden">
                        <img {...imgProps(img.preview, { width: 256 })} className="w-full aspect-square object-cover" />
                        {i === 0 && (
                          <span className="absolute top-2 left-2 px-2 py-0.5 rounded-full bg-primary text-black text-[10px] font-bold flex items-center gap-1"><Star size={10} /> Principale</span>
                        )}
                        <button type="button" onClick={() => setImages(images.filter((_, j) => j !== i))} className="absolute top-2 right-2 w-6 h-6 grid place-items-center rounded-full bg-destructive text-white opacity-90 hover:opacity-100"><X size={12} /></button>
                        <div className="absolute inset-x-0 bottom-0 flex justify-between p-1.5 bg-gradient-to-t from-black/70 to-transparent">
                          <button
                            type="button"
                            disabled={i === 0}
                            onClick={() => { const n = [...images];[n[i - 1], n[i]] = [n[i], n[i - 1]]; setImages(n); }}
                            className="w-7 h-7 grid place-items-center rounded-lg bg-white/90 text-black disabled:opacity-30 hover:bg-white"
                            title="Reculer d'une position"
                          ><ChevronLeft size={14} /></button>
                          <span className="text-white text-[10px] font-bold self-center">{i + 1}/{images.length}</span>
                          <button
                            type="button"
                            disabled={i === images.length - 1}
                            onClick={() => { const n = [...images];[n[i + 1], n[i]] = [n[i], n[i + 1]]; setImages(n); }}
                            className="w-7 h-7 grid place-items-center rounded-lg bg-white/90 text-black disabled:opacity-30 hover:bg-white"
                            title="Avancer d'une position"
                          ><ChevronRight size={14} /></button>
                        </div>
                      </div>
                    ))}
                  </div>
                )}
                <div className="grid gap-3 sm:grid-cols-[minmax(0,1fr)_auto] items-stretch">
                  <button type="button" onClick={() => fileRef.current?.click()} className="w-full border-2 border-dashed border-border rounded-2xl p-10 text-center hover:border-primary transition cursor-pointer">
                    <Upload className="mx-auto mb-3 text-muted-foreground" size={32} />
                    <p className="font-semibold">Cliquez pour ajouter des images</p>
                    <p className="text-xs text-muted-foreground mt-1">PNG, JPG • 1000×1000 px recommandé (max 8)</p>
                  </button>
                  <button type="button" disabled={!aiImgEnabled} onClick={() => aiImgEnabled && setAiImgOpen(true)} className="sm:w-52 rounded-2xl bg-gradient-primary text-black p-6 text-center font-semibold text-sm flex flex-col items-center justify-center gap-2 hover:opacity-90 disabled:cursor-not-allowed disabled:bg-none disabled:bg-muted disabled:text-muted-foreground disabled:hover:opacity-100">
                    <Sparkles size={22} />
                    Générer avec l'IA
                    <span className="text-[11px] font-normal opacity-90">{aiImgEnabled ? "Vos photos sous les meilleurs angles" : "Bientôt disponible"}</span>
                  </button>
                </div>
                <input ref={fileRef} type="file" multiple accept="image/*" hidden onChange={(e) => addImages(e.target.files)} />

              </div>

              {type === "virtual" && (
                <div className="bg-card border border-border rounded-2xl p-6">
                  <h3 className="font-bold mb-4 flex items-center gap-2"><FileText size={16} /> Fichiers téléchargeables</h3>
                  {virtualFiles.length > 0 && (
                    <div className="space-y-2 mb-4">
                      {virtualFiles.map((f, i) => (
                        <div key={i} className="flex items-center gap-3 border border-border rounded-xl p-3">
                          <FileText size={16} className="text-primary" />
                          <span className="flex-1 text-sm truncate">{f.name}</span>
                          <a href={f.url} target="_blank" className="text-xs text-primary">Voir</a>
                          <button onClick={() => setVirtualFiles(virtualFiles.filter((_, j) => j !== i))} className="text-destructive"><Trash2 size={14} /></button>
                        </div>
                      ))}
                    </div>
                  )}
                  <button type="button" disabled={uploadingVF} onClick={() => vfileRef.current?.click()} className="w-full border-2 border-dashed border-border rounded-2xl p-8 text-center hover:border-primary disabled:opacity-50">
                    <Upload className="mx-auto mb-2 text-muted-foreground" size={24} />
                    <p className="font-semibold text-sm">{uploadingVF ? "Upload en cours..." : "Ajouter un fichier (PDF, ZIP, MP3, etc. — max 50 Mo)"}</p>
                  </button>
                  <input ref={vfileRef} type="file" hidden onChange={(e) => addVirtualFile(e.target.files)} />
                </div>
              )}
            </div>
          )}

          {step === 3 && (
            <div className="space-y-4">
              {/* Caractéristiques (specs) */}
              <div className="bg-card border border-border rounded-2xl p-6">
                <div className="flex items-center justify-between mb-4">
                  <h3 className="font-bold">Caractéristiques techniques</h3>
                  <button onClick={() => suggestSpecs()} className="text-xs px-3 py-1.5 rounded-full bg-secondary font-semibold">⚡ Pré-remplir</button>
                </div>
                {specs.length === 0 && <p className="text-sm text-muted-foreground mb-3">Cliquez sur « Pré-remplir » pour charger les caractéristiques typiques de la catégorie « {form.category || "votre produit"} ».</p>}
                <div className="space-y-2">
                  <datalist id="amashia-brands">{BRANDS.map((b) => <option key={b} value={b} />)}</datalist>
                  {specs.map((s, i) => (
                    <div key={i} className="grid grid-cols-[1fr_1.5fr_auto] gap-2">
                      <input placeholder="Nom (ex: RAM)" value={s.name} onChange={(e) => setSpecs(specs.map((x, j) => j === i ? { ...x, name: capFirst(e.target.value) } : x))} className={inp} />
                      <input list={/^marque$/i.test(s.name.trim()) ? "amashia-brands" : undefined} placeholder={/^marque$/i.test(s.name.trim()) && BRANDS.length ? "Choisir ou saisir la marque" : SPEC_EXAMPLES[s.name] ? `ex: ${SPEC_EXAMPLES[s.name]}` : "Valeur"} value={s.value} onChange={(e) => setSpecs(specs.map((x, j) => j === i ? { ...x, value: capFirst(e.target.value) } : x))} className={inp} />
                      <button onClick={() => setSpecs(specs.filter((_, j) => j !== i))} className="w-10 grid place-items-center rounded-xl bg-destructive/10 text-destructive"><Trash2 size={14} /></button>
                    </div>
                  ))}
                </div>
                <button onClick={() => setSpecs([...specs, { name: "", value: "" }])} className="mt-3 w-full py-2.5 rounded-xl border border-dashed border-border text-sm flex items-center justify-center gap-2"><Plus size={14} /> Ajouter une caractéristique</button>
              </div>

              {/* Attributs (variantes) */}
              {(type === "variable" || type === "simple") && (
                <div className="bg-card border border-border rounded-2xl p-6">
                  <h3 className="font-bold mb-4">Attributs {type === "variable" && <span className="text-xs text-primary font-normal">(génèrent les variantes)</span>}</h3>
                  {attrs.length > 0 && (
                    <div className="space-y-2 mb-4">
                      {attrs.map((a, i) => {
                        const setPrice = (v: string, price: string) =>
                          setAttrs(attrs.map((x, j) => (j === i ? { ...x, prices: { ...(x.prices ?? {}), [v]: price.replace(/[^0-9]/g, "") } } : x)));
                        const removeValue = (v: string) =>
                          setAttrs(attrs.flatMap((x, j) => {
                            if (j !== i) return [x];
                            const values = x.values.filter((y) => y !== v);
                            const prices = { ...(x.prices ?? {}) }; delete prices[v];
                            return values.length ? [{ ...x, values, prices }] : [];
                          }));
                        return (
                          <div key={i} className="border border-border rounded-xl p-3">
                            <div className="flex items-center gap-3">
                              <p className="flex-1 font-semibold text-sm">{a.name}</p>
                              <button onClick={() => setAttrs(attrs.filter((_, j) => j !== i))} className="w-7 h-7 grid place-items-center rounded-lg bg-destructive/10 text-destructive" aria-label={`Supprimer ${a.name}`}><Trash2 size={12} /></button>
                            </div>
                            <p className="mt-0.5 text-[11px] text-muted-foreground">Prix différent pour une valeur ? Indiquez-le ; laissez vide pour garder le prix du produit{priceNum > 0 ? ` (${priceNum.toLocaleString("fr-FR")} FCFA)` : ""}.</p>
                            <div className="mt-2 grid gap-1.5 sm:grid-cols-2">
                              {a.values.map((v) => (
                                <div key={v} className="flex items-center gap-2 rounded-lg bg-secondary/60 py-1 pl-1.5 pr-1">
                                  {isColorAttr(a.name) ? <ColorSwatch value={v} size={18} /> : null}
                                  <span className="min-w-0 flex-1 truncate text-xs font-medium">{isColorAttr(a.name) ? colorParts(v).name : v}</span>
                                  <div className="relative w-28 shrink-0">
                                    <input
                                      inputMode="numeric"
                                      value={a.prices?.[v] ?? ""}
                                      onChange={(e) => setPrice(v, e.target.value)}
                                      placeholder={priceNum > 0 ? String(priceNum) : "Prix"}
                                      aria-label={`Prix pour ${v}`}
                                      className="h-8 w-full rounded-lg border border-border bg-background pl-2 pr-11 text-xs"
                                    />
                                    <span className="pointer-events-none absolute right-2 top-1/2 -translate-y-1/2 text-[10px] text-muted-foreground">FCFA</span>
                                  </div>
                                  <button onClick={() => removeValue(v)} className="grid h-6 w-6 shrink-0 place-items-center rounded text-muted-foreground hover:text-destructive" aria-label={`Retirer ${v}`}><X size={12} /></button>
                                </div>
                              ))}
                            </div>
                          </div>
                        );
                      })}
                    </div>
                  )}
                  {(() => {
                    const preset = ATTR_PRESETS[newAttr.name];
                    const isColor = preset?.type === "color";
                    const selected = newAttr.values ? newAttr.values.split(",").map(s => s.trim()).filter(Boolean) : [];
                    const toggle = (v: string) => {
                      const next = selected.includes(v) ? selected.filter((x) => x !== v) : [...selected, v];
                      setNewAttr({ ...newAttr, values: next.join(", ") });
                    };
                    const effName = newAttr.name === "Personnalisé" ? customAttrName.trim() : newAttr.name;
                    return (
                      <div className="space-y-3">
                        <div className="grid grid-cols-[1fr_auto] gap-2">
                          <Select value={newAttr.name} onChange={(e) => { setNewAttr({ name: e.target.value, values: "" }); setCustomAttrName(""); }} className={inp}>
                            <option value="">— Sélectionner un attribut —</option>
                            {Object.keys(ATTR_PRESETS).map((n) => <option key={n} value={n}>{n}</option>)}
                          </Select>
                          <button onClick={addAttr} disabled={!effName || !newAttr.values} className="px-4 rounded-xl bg-gradient-primary text-black text-sm font-semibold flex items-center gap-1 disabled:opacity-40"><Plus size={14} /> Ajouter</button>
                        </div>

                        {newAttr.name === "Personnalisé" && (
                          <input
                            autoFocus
                            placeholder="Nom de l'attribut personnalisé (ex : Taille, Parfum, Longueur…)"
                            value={customAttrName}
                            onChange={(e) => setCustomAttrName(e.target.value)}
                            className={inp}
                          />
                        )}

                        {newAttr.name && (
                          <div className="border border-border rounded-xl p-3 bg-background/50">
                            <p className="text-xs font-semibold mb-2 text-muted-foreground">Valeurs pour « {effName || "attribut personnalisé"} »</p>

                            {isColor && <ColorPicker selected={selected} onToggle={toggle} />}


                            {!isColor && preset && preset.values.length > 0 && (
                              <div className="flex flex-wrap gap-1.5">
                                {preset.values.map((v) => {
                                  const on = selected.includes(v);
                                  return (
                                    <button key={v} type="button" onClick={() => toggle(v)} className={`px-3 py-1.5 rounded-full text-xs font-semibold border transition ${on ? "border-primary bg-primary text-black" : "border-border hover:border-primary/50"}`}>
                                      {v}
                                    </button>
                                  );
                                })}
                              </div>
                            )}

                            {/* Live preview of the values entered */}
                            {!isColor && selected.length > 0 && (
                              <div className="mt-2 flex flex-wrap gap-1.5">
                                {selected.map((v) => (
                                  <span key={v} className="flex items-center gap-1.5 px-2.5 py-1 rounded-full bg-primary/10 text-primary text-xs font-semibold">
                                    {v}
                                    <button type="button" onClick={() => toggle(v)} className="text-destructive"><X size={11} /></button>
                                  </span>
                                ))}
                              </div>
                            )}

                            {!isColor && (
                              <div className="mt-2 grid grid-cols-[1fr_auto] gap-2">
                                <input
                                  value={valueDraft}
                                  onChange={(e) => setValueDraft(e.target.value)}
                                  placeholder={preset?.values.length ? "+ Ajouter une valeur personnalisée" : "Saisissez une valeur (ex : 42, Rouge, 500 ml)"}
                                  onKeyDown={(e) => {
                                    if (e.key === "Enter") {
                                      e.preventDefault();
                                      const v = valueDraft.trim();
                                      if (v && !selected.includes(v)) toggle(v);
                                      setValueDraft("");
                                    }
                                  }}
                                  className={inp}
                                />
                                <button
                                  type="button"
                                  onClick={() => {
                                    const v = valueDraft.trim();
                                    if (!v) return;
                                    if (!selected.includes(v)) toggle(v);
                                    setValueDraft("");
                                  }}
                                  disabled={!valueDraft.trim()}
                                  className="px-4 rounded-xl bg-secondary text-sm font-semibold flex items-center gap-1 disabled:opacity-40"
                                >
                                  <Plus size={14} /> Valeur
                                </button>
                              </div>
                            )}
                          </div>
                        )}

                      </div>
                    );
                  })()}
                  {type === "variable" && attrs.length > 0 && (
                    <button onClick={generateVariants} className="mt-4 w-full py-2.5 rounded-xl bg-secondary text-sm font-semibold">Générer les variantes</button>
                  )}
                </div>
              )}

              {/* Images par couleur : uniquement si l'attribut « Couleur » est renseigné */}
              {colorValues.length > 0 && colorMode === "colors" && (
                <p className="rounded-2xl border border-border bg-card p-4 text-xs text-muted-foreground">Couleurs affichées en pastilles, sans photo par couleur. <button type="button" onClick={() => setColorMode("photos")} className="font-bold text-primary">Ajouter des photos par couleur</button></p>
              )}
              {colorValues.length > 0 && colorMode !== "colors" && (
                <div className="bg-card border border-border rounded-2xl p-6">
                  <h3 className="font-bold mb-1">Images par couleur</h3>
                  <p className="text-xs text-muted-foreground mb-4">
                    Ajoutez les photos du produit dans chaque couleur. Sur Amachia, le client verra une vignette par couleur
                    et les photos changeront quand il choisit une couleur. Sans photo, la couleur s'affiche en pastille ronde.
                  </p>
                  <div className="space-y-3">
                    {variantImages.map((g) => (
                      <div key={g.id} className="border border-border rounded-xl p-3">
                        <div className="flex items-center gap-2 mb-3">
                          <ColorSwatch value={g.label} size={22} />
                          <span className="flex-1 min-w-0 truncate font-semibold text-sm">{colorParts(g.label).name}</span>
                          <span className="text-[11px] text-muted-foreground">{g.images.length} photo{g.images.length > 1 ? "s" : ""}</span>
                        </div>
                        <div className="flex flex-wrap gap-2">
                          {g.images.map((u) => (
                            <div key={u} className="relative w-20 h-20 rounded-xl overflow-hidden border border-border">
                              <img {...imgProps(u, { width: 128 })} alt={g.label} className="w-full h-full object-cover" />
                              <button
                                onClick={() => setVariantImages((prev) => prev.map((x) => x.id === g.id ? { ...x, images: x.images.filter((i) => i !== u) } : x))}
                                className="absolute top-1 right-1 w-5 h-5 grid place-items-center rounded-full bg-destructive text-white"
                                aria-label="Retirer la photo"
                              >
                                <X size={10} />
                              </button>
                            </div>
                          ))}
                          <label className="w-20 h-20 rounded-xl border border-dashed border-border grid place-items-center cursor-pointer text-muted-foreground hover:border-primary hover:text-primary transition">
                            {uploadingVI === g.id ? (
                              <span className="text-[10px]">Envoi…</span>
                            ) : (
                              <span className="flex flex-col items-center gap-1"><Upload size={16} /><span className="text-[10px]">Ajouter</span></span>
                            )}
                            <input type="file" accept="image/*" multiple className="hidden" disabled={uploadingVI === g.id} onChange={(e) => { const picked = Array.from(e.currentTarget.files ?? []); e.currentTarget.value = ""; void addVariantImages(g.id, picked); }} />
                          </label>
                        </div>
                      </div>
                    ))}
                  </div>
                </div>
              )}



              {type === "variable" && variants.length > 0 && (
                <div className="bg-card border border-border rounded-2xl p-6">
                  <h3 className="font-bold mb-4">Variantes ({variants.length})</h3>
                  <div className="space-y-2 max-h-80 overflow-y-auto">
                    {variants.map((v, i) => (
                      <div key={v.id} className="border border-border rounded-xl p-3 grid grid-cols-[1fr_auto_auto] gap-2 items-center text-sm">
                        <div className="text-xs">{Object.entries(v.combo).map(([k, val]) => `${k}: ${val}`).join(" / ")}</div>
                        <input placeholder="Prix" value={v.price} onChange={(e) => setVariants(variants.map((x, j) => j === i ? { ...x, price: e.target.value } : x))} className="w-24 bg-background border border-border rounded-lg px-2 py-1.5 text-xs" />
                        <input placeholder="Stock" value={v.stock} onChange={(e) => setVariants(variants.map((x, j) => j === i ? { ...x, stock: e.target.value } : x))} className="w-20 bg-background border border-border rounded-lg px-2 py-1.5 text-xs" />
                      </div>
                    ))}
                  </div>
                </div>
              )}

              {type === "bundle" && (
                <div className="bg-card border border-border rounded-2xl p-6">
                  <h3 className="font-bold mb-1">Composition du pack</h3>
                  <p className="text-xs text-muted-foreground mb-4">Sélectionnez des produits de votre catalogue ou ajoutez-en manuellement.</p>
                  {bundleItems.map((b, i) => (
                    <div key={i} className="grid grid-cols-[1fr_80px_auto] gap-2 mb-2">
                      {myProducts.length > 0 ? (
                        <Select value={b.product_id || ""} onChange={(e) => {
                          const p = myProducts.find((x) => x.id === e.target.value);
                          setBundleItems(bundleItems.map((x, j) => j === i ? { ...x, product_id: e.target.value, name: p?.name || x.name } : x));
                        }} className={inp}>
                          <option value="">— Saisir manuellement —</option>
                          {myProducts.map((p) => <option key={p.id} value={p.id}>{p.name} ({fmtFCFA(p.price)} FCFA)</option>)}
                        </Select>
                      ) : (
                        <input placeholder="Nom du produit" value={b.name} onChange={(e) => setBundleItems(bundleItems.map((x, j) => j === i ? { ...x, name: e.target.value } : x))} className={inp} />
                      )}
                      {!b.product_id && <input placeholder="Nom" value={b.name} onChange={(e) => setBundleItems(bundleItems.map((x, j) => j === i ? { ...x, name: e.target.value } : x))} className={inp + " col-span-1"} />}
                      <input type="number" placeholder="Qté" value={b.qty} onChange={(e) => setBundleItems(bundleItems.map((x, j) => j === i ? { ...x, qty: e.target.value } : x))} className={inp} />
                      <button onClick={() => setBundleItems(bundleItems.filter((_, j) => j !== i))} className="w-10 grid place-items-center rounded-xl bg-destructive/10 text-destructive"><Trash2 size={14} /></button>
                    </div>
                  ))}
                  <button onClick={() => setBundleItems([...bundleItems, { name: "", qty: "1" }])} className="w-full py-2.5 rounded-xl border border-dashed border-border text-sm flex items-center justify-center gap-2"><Plus size={14} /> Ajouter au pack</button>
                </div>
              )}
            </div>
          )}

          {step === 4 && (
            <div className="bg-card border border-border rounded-2xl p-6 space-y-4">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <h3 className="font-bold">Prix & Stock</h3>
                <button type="button" onClick={() => setPriceTip(true)} className="inline-flex items-center gap-1 text-xs text-primary hover:underline"><Sparkles size={12} /> Conseil prix</button>
              </div>
              <div className="grid md:grid-cols-2 gap-4">
                <div>
                  <label className="block text-sm mb-2">Prix de vente (FCFA, TTC) *</label>
                  <input type="number" value={form.price} onChange={(e) => set("price", e.target.value)} className={inp} />
                  <p className="text-[11px] text-muted-foreground mt-1">Prix unique, affiché et payé par tous les clients (membres Prime ou non).</p>
                  {charm && (
                    <button type="button" onClick={() => set("price", String(charm))} className="mt-2 inline-flex items-center gap-1.5 rounded-full bg-primary/15 px-3 py-1 text-xs font-semibold text-primary hover:bg-primary/25">
                      <Sparkles size={12} /> Essayer {fmtFCFA(charm)} FCFA (prix psychologique)
                    </button>
                  )}
                </div>
                <div>
                  <label className="block text-sm mb-2">Prix normal (FCFA)</label>
                  <input type="number" value={form.compare_at_price} onChange={(e) => set("compare_at_price", e.target.value)} className={`${inp} ${compareError ? "!border-destructive focus:!ring-destructive" : ""}`} placeholder="Optionnel" aria-invalid={!!compareError} />
                  {compareError
                    ? <p className="mt-1 text-xs font-medium text-destructive">{compareError}</p>
                    : <p className="text-[11px] text-muted-foreground mt-1">Affiché <span className="line-through">barré</span> à côté du prix de vente pour montrer la réduction. Il doit être supérieur au prix de vente.</p>}
                </div>
              </div>

              {form.compare_at_price && Number(form.compare_at_price) > priceNum && priceNum > 0 && (
                <div className="rounded-xl p-3 bg-primary/10 border border-primary/30 text-sm">
                  <span className="text-muted-foreground line-through mr-2">{fmtFCFA(form.compare_at_price)} FCFA</span>
                  <span className="font-bold text-primary">{fmtFCFA(priceNum)} FCFA</span>
                  <span className="ml-2 px-2 py-0.5 rounded-full bg-primary text-black text-xs font-bold">
                    -{Math.round((1 - priceNum / Number(form.compare_at_price)) * 100)}%
                  </span>
                </div>
              )}

              <div className="border-t border-border pt-4">
                <label className="block text-sm mb-2">Prix d'achat (FCFA)</label>
                <input type="number" value={form.purchase_price} onChange={(e) => set("purchase_price", e.target.value)} className={inp} />
                <p className="text-[11px] text-muted-foreground mt-1">Sert au calcul automatique de vos bénéfices et de la marge.</p>
              </div>

              {priceNum > 0 && costNum > 0 && (
                <div className="rounded-xl p-4 bg-emerald-500/10 border border-emerald-500/30 flex items-center gap-3">
                  <TrendingUp className="text-emerald-400" size={20} />
                  <div className="flex-1 text-sm">
                    <p className="font-bold text-emerald-400">Bénéfice estimé : {fmtFCFA(profit)} FCFA</p>
                    <p className="text-xs text-muted-foreground">Marge : {margin}%</p>
                  </div>
                </div>
              )}
              {type !== "virtual" && <div><label className="block text-sm mb-2">Quantité en stock</label><input type="number" value={form.stock} onChange={(e) => set("stock", e.target.value)} className={inp} /></div>}
              <p className="text-[11px] text-muted-foreground">À la dernière étape, « Publier sur Amachia » met le produit en ligne ; « Enregistrer en brouillon » le garde hors ligne.</p>
            </div>
          )}

          {step === 5 && (
            <div className="bg-card border border-border rounded-2xl p-6 space-y-4">
              <h3 className="font-bold mb-2">Vérification & bénéfices</h3>
              <div className="grid grid-cols-3 gap-3">
                <div className="bg-secondary rounded-xl p-3"><p className="text-xs text-muted-foreground">Prix de vente</p><p className="font-bold text-primary">{fmtFCFA(priceNum)} FCFA</p></div>
                <div className="bg-secondary rounded-xl p-3"><p className="text-xs text-muted-foreground">Prix d'achat</p><p className="font-bold">{fmtFCFA(costNum)} FCFA</p></div>
                <div className="bg-emerald-500/10 border border-emerald-500/30 rounded-xl p-3"><p className="text-xs text-muted-foreground">Bénéfice ({margin}%)</p><p className="font-bold text-emerald-400">{fmtFCFA(profit)} FCFA</p></div>
              </div>
              <div className="rounded-2xl border border-amber-400/50 bg-amber-500/10 p-4 text-sm">
                <p className="font-bold">Avant de publier : comment votre produit reste visible</p>
                <ul className="mt-1.5 list-disc space-y-1 pl-5 text-xs text-muted-foreground">
                  <li><b className="text-foreground">Rupture de stock</b> : le produit est retiré automatiquement de la marketplace. Remettez-le en stock en un clic depuis « Mes produits ».</li>
                  <li><b className="text-foreground">45 jours sans aucune vente</b> : le produit est retiré automatiquement. Vous êtes prévenu 10 jours avant, et un bouton « Republier » le remet en ligne pour 45 jours.</li>
                </ul>
              </div>
              <div className="rounded-2xl border border-border p-4">
                <button type="button" onClick={() => setLoc((l) => ({ ...l, on: !l.on, err: "" }))} className="flex w-full items-center justify-between gap-3 text-left">
                  <span><span className="block font-semibold text-sm">Géolocaliser ce produit</span>
                    <span className="block text-xs text-muted-foreground">Le produit se trouve ailleurs que dans votre boutique ? Le livreur viendra le récupérer à cette position. Désactivé : adresse par défaut de votre boutique.</span></span>
                  <span className={`relative h-6 w-11 shrink-0 rounded-full transition ${loc.on ? "bg-primary" : "bg-muted-foreground/30"}`}><span className={`absolute top-0.5 size-5 rounded-full bg-white shadow transition-all ${loc.on ? "left-[22px]" : "left-0.5"}`} /></span>
                </button>
                {loc.on && (
                  <div className="mt-3 space-y-2">
                    <button type="button" onClick={locate} disabled={loc.busy} className="w-full rounded-xl bg-secondary py-2.5 text-sm font-semibold disabled:opacity-60">
                      {loc.busy ? "Recherche de la position…" : loc.lat != null ? "Mettre à jour avec ma position actuelle" : "Partager ma position actuelle"}
                    </button>
                    {loc.lat != null && <p className="text-xs text-emerald-600">Position enregistrée ({loc.lat.toFixed(5)}, {loc.lng!.toFixed(5)}){loc.acc != null ? ` · précision ${loc.acc} m` : ""}. <a className="underline" href={`https://www.google.com/maps?q=${loc.lat},${loc.lng}`} target="_blank" rel="noreferrer">Voir sur la carte</a></p>}
                    {loc.err && <p className="text-xs text-destructive">{loc.err}</p>}
                    <input value={loc.label} onChange={(e) => setLoc((l) => ({ ...l, label: e.target.value }))} maxLength={80} placeholder="Nom du lieu (ex. Entrepôt Mvog-Ada)" className="w-full rounded-xl border border-border bg-background px-3 py-2.5 text-sm" />
                    <input value={loc.address} onChange={(e) => setLoc((l) => ({ ...l, address: e.target.value }))} maxLength={200} placeholder="Repère pour le livreur (facultatif)" className="w-full rounded-xl border border-border bg-background px-3 py-2.5 text-sm" />
                    <p className="text-[11px] text-muted-foreground">Placez-vous à l'endroit où se trouve le produit avant de partager la position.</p>
                  </div>
                )}
              </div>
              <div className="flex flex-col sm:flex-row gap-3">
                <button onClick={() => submit(false)} disabled={saving || !!compareError || (loc.on && loc.lat == null)} className="cta-sweep flex-1 py-3.5 rounded-full bg-gradient-primary text-black font-semibold shadow-elegant disabled:opacity-50">
                  {saving ? "Publication…" : "Publier sur Amachia"}
                </button>
                <button onClick={() => submit(true)} disabled={saving} className="flex-1 py-3.5 rounded-full bg-secondary font-semibold disabled:opacity-50">Enregistrer en brouillon</button>
              </div>
            </div>
          )}

          {/* Mobile : barre d'actions épinglée en bas ; ordinateur : sous le formulaire */}
          <div className="hidden items-center justify-between gap-3 lg:flex">
            <button disabled={step === 0} onClick={() => setStep(step - 1)} className="px-5 py-2.5 rounded-full bg-secondary text-sm font-semibold disabled:opacity-40 flex items-center gap-2"><ArrowLeft size={15} /> Précédent</button>
            {step < STEPS.length - 1 && <button disabled={!canNext()} onClick={() => setStep(step + 1)} className="cta-sweep px-5 py-2.5 rounded-full bg-primary text-black text-sm font-bold disabled:opacity-40 flex items-center gap-2">Suivant <ArrowRight size={15} /></button>}
          </div>
          {/* Mobile : barre collée tout en bas de l'écran (rendue hors des blocs animés pour rester vraiment épinglée) */}
          <BottomBar>
            <div className="fixed inset-x-0 bottom-0 z-40 flex items-center justify-between gap-3 border-t border-border bg-background/95 px-4 pt-2 pb-[max(0.5rem,env(safe-area-inset-bottom))] backdrop-blur shadow-[0_-8px_30px_-12px_rgba(0,0,0,0.5)] lg:hidden">
              <button disabled={step === 0} onClick={() => setStep(step - 1)} className="h-10 px-4 rounded-full bg-secondary text-sm font-semibold disabled:opacity-40 flex items-center gap-1.5"><ArrowLeft size={15} /> Précédent</button>
              <span className="text-xs font-semibold text-muted-foreground">Étape {step + 1}/{STEPS.length}</span>
              {step < STEPS.length - 1 ? (
                <button disabled={!canNext()} onClick={() => setStep(step + 1)} className="cta-sweep h-10 px-5 rounded-full bg-primary text-black text-sm font-bold disabled:opacity-40 flex items-center gap-1.5">Suivant <ArrowRight size={15} /></button>
              ) : <span className="w-[96px]" />}
            </div>
          </BottomBar>
          <div className="h-16 lg:hidden" />
        </div>

        {/* Live preview */}
        <div className="lg:sticky lg:top-6 lg:self-start space-y-4">
          <div className="bg-card border border-border rounded-2xl overflow-hidden">
            <div className="aspect-square bg-secondary relative">
              {images[0] ? <img {...imgProps(images[0].preview, { width: 384 })} className="w-full h-full object-cover" /> : <div className="w-full h-full grid place-items-center text-muted-foreground text-sm">Aperçu image</div>}
              <span className="absolute top-3 left-3 px-3 py-1 rounded-full bg-primary text-black text-xs font-bold">{type}</span>
            </div>
            <div className="p-4 space-y-2">
              <p className="font-bold">{form.name || "Nom du produit"}</p>
              {form.category && <p className="text-xs text-muted-foreground">{form.category}</p>}
              <div className="flex items-baseline gap-2 flex-wrap">
                <p className="text-2xl font-extrabold text-primary">{priceNum ? fmtFCFA(priceNum) + " FCFA" : "—"}</p>
                {form.compare_at_price && Number(form.compare_at_price) > priceNum && (
                  <span className="text-sm text-muted-foreground line-through">{fmtFCFA(form.compare_at_price)} FCFA</span>
                )}
              </div>
              {specs.filter((s) => s.name && s.value).length > 0 && (
                <div className="pt-2 border-t border-border">
                  <p className="text-xs font-semibold mb-1">Caractéristiques</p>
                  <ul className="text-[11px] text-muted-foreground space-y-0.5">
                    {specs.filter((s) => s.name && s.value).slice(0, 5).map((s, i) => <li key={i}><span className="text-foreground">{s.name}:</span> {s.value}</li>)}
                  </ul>
                </div>
              )}
            </div>
          </div>
          {priceNum > 0 && costNum > 0 && (
            <div className="bg-card border border-border rounded-2xl p-4">
              <p className="text-xs font-semibold mb-2 flex items-center gap-1"><TrendingUp size={12} /> Analytique bénéfices</p>
              <SpecTable ops minWidth={240} rows={[
                { label: "Prix de vente", op: "+", value: `${fmtFCFA(priceNum)} FCFA` },
                { label: "Coût d'achat", op: "−", value: `${fmtFCFA(costNum)} FCFA` },
                { label: "Marge", value: `${margin} %` },
              ]} total={{ label: "Bénéfice unitaire", value: `${fmtFCFA(profit)} FCFA` }} />
            </div>
          )}
        </div>
      </div>
      {colorAsk && (
        <div className="fixed inset-0 z-[130] grid place-items-center bg-black/60 p-4" onClick={() => { setColorAsk(false); setColorMode("colors"); }}>
          <div className="w-full max-w-md rounded-2xl border border-border bg-card p-5" onClick={(e) => e.stopPropagation()}>
            <h3 className="text-lg font-bold">Photos par couleur ?</h3>
            <p className="mt-1 text-sm text-muted-foreground">Vous avez choisi des couleurs ({colorValues.join(", ")}). Voulez-vous ajouter des photos du produit dans chaque couleur, ou seulement proposer les couleurs ?</p>
            <div className="mt-4 grid gap-2">
              <button onClick={() => { setColorMode("photos"); setColorAsk(false); }} className="rounded-xl bg-primary px-4 py-3 text-sm font-bold text-black">Ajouter des photos pour chaque couleur</button>
              <button onClick={() => { setColorMode("colors"); setColorAsk(false); }} className="rounded-xl border border-border px-4 py-3 text-sm font-semibold">Seulement sélectionner les couleurs</button>
            </div>
            <p className="mt-3 text-[11px] text-muted-foreground">Avec des photos, le client voit le produit dans la couleur choisie. Sans photo, chaque couleur s'affiche en pastille ronde.</p>
          </div>
        </div>
      )}
      {aiOpen && (
        <AiSeoModal
          initialName={form.name}
          initialCategory={form.category}
          initialPrice={form.price}
          specs={specs}
          attributes={attrs.map((x) => ({ name: x.name, values: x.values.map((v) => (isColorAttr(x.name) ? colorParts(v).name : v)) }))}
          currentDescription={form.description}
          onClose={() => setAiOpen(false)}
          onApply={({ name, description, category }) => setForm((f) => ({ ...f, name, description, category: category || f.category }))}
        />
      )}
      {aiImgOpen && aiImgEnabled && (
        <AiImageModal
          productName={form.name}
          category={form.category}
          description={form.description}
          formImages={images}
          onFormImageUploaded={(preview, url) => setImages((prev) => prev.map((img) => (img.preview === preview ? { preview: url, existing: true } : img)))}
          onAddUrls={(urls) => setImages((prev) => [...prev, ...urls.filter((u) => !prev.some((p) => p.preview === u)).map((u) => ({ preview: u, existing: true }))].slice(0, 8))}
          onClose={() => setAiImgOpen(false)}
        />
      )}
    </DashboardLayout>
  );
}

/** Rend son contenu directement dans <body> : un élément « fixed » placé dans un bloc animé
 *  (transform) ne serait plus collé au bas de l'écran. */
function BottomBar({ children }: { children: React.ReactNode }) {
  const [el, setEl] = useState<HTMLElement | null>(null);
  useEffect(() => setEl(document.body), []);
  return el ? createPortal(children, el) : null;
}

/**
 * Rattachement au produit de référence (même produit vendu par d'autres vendeurs). Autonome : un produit très proche
 * (titre ≥ 60 % ou même photo) est rattaché automatiquement, même sans confirmation. Le vendeur peut confirmer
 * (« Oui, c'est le même ») ou corriger (« Non, c'est un autre produit ») : seul ce refus empêche le rattachement.
 */
function RefMatch({ title, imageUrl, value, onChange, declined, onDecline }: { title: string; imageUrl?: string; value: string | null; onChange: (v: string | null) => void; declined: boolean; onDecline: () => void }) {
  type Sug = { ref_id: string; title: string; brand: string | null; score: number; image: string | null; variants: string[]; byImage?: boolean };
  const [sugs, setSugs] = useState<Sug[]>([]);
  const [imgSugs, setImgSugs] = useState<Sug[]>([]);
  const [confirmed, setConfirmed] = useState(false);
  const autoRef = useRef<string | null>(null);
  // photo proche (reconnaissance d'image côté serveur)
  useEffect(() => {
    if (!imageUrl) { setImgSugs([]); return; }
    let alive = true;
    void supabase.functions.invoke("image-embed", { body: { mode: "match", image_url: imageUrl } })
      .then(({ data }) => { if (alive) setImgSugs(((data as { matches?: Sug[] } | null)?.matches ?? []).map((m) => ({ ...m, byImage: true }))); })
      .catch(() => {});
    return () => { alive = false; };
  }, [imageUrl]);
  useEffect(() => {
    const t = title.trim();
    if (t.length < 6) { setSugs([]); return; }
    const h = setTimeout(async () => {
      const { data } = await (supabase as any).rpc("seller_ref_suggestions", { _title: t, _category: null });
      setSugs((data as Sug[]) ?? []);
    }, 700);
    return () => clearTimeout(h);
  }, [title]);
  const all = [...imgSugs, ...sugs.filter((x) => !imgSugs.some((y) => y.ref_id === x.ref_id))];
  const best = all[0];
  const strong = !!best && (best.byImage || best.score >= 0.6);
  // rattachement automatique dès qu'un produit très proche est détecté (sans attendre de confirmation)
  useEffect(() => {
    if (declined || !strong || !best) return;
    if (!value || value === autoRef.current) { if (value !== best.ref_id) { autoRef.current = best.ref_id; onChange(best.ref_id); } }
  }, [best?.ref_id, strong, declined]); // eslint-disable-line react-hooks/exhaustive-deps
  const chosen = all.find((x) => x.ref_id === value);
  if (value && chosen) return (
    <div className={`rounded-xl border p-3 text-sm ${confirmed ? "border-emerald-500/40 bg-emerald-500/10" : "border-primary/40 bg-primary/5"}`}>
      <div className="flex gap-3">
        {chosen.image && <img src={chosen.image} alt="" className="h-14 w-14 shrink-0 rounded-lg object-cover" />}
        <div className="min-w-0">
          <p>{confirmed ? "Rattaché (confirmé) au produit" : "Rattaché automatiquement au produit"} <b>{chosen.title}</b>{chosen.brand ? ` (${chosen.brand})` : ""}, déjà vendu sur Amachia.</p>
          <p className="text-[11px] text-muted-foreground">Choisissez bien votre variante (couleur, taille) dans les attributs.{chosen.byImage ? " Détecté grâce à votre photo." : ""}</p>
        </div>
      </div>
      {!confirmed && (
        <div className="mt-2 flex flex-wrap gap-2">
          <button type="button" onClick={() => setConfirmed(true)} className="rounded-full bg-primary px-3 py-1.5 text-xs font-bold text-black">Oui, c'est le même produit</button>
          <button type="button" onClick={onDecline} className="rounded-full border border-border px-3 py-1.5 text-xs font-semibold">Non, c'est un autre produit</button>
        </div>
      )}
      <p className="mt-2 text-[11px] text-muted-foreground">La confirmation est facultative : sans réponse, le rattachement est conservé. Si un autre vendeur n'a plus ce produit, Amachia pourra vous transférer ses commandes.</p>
    </div>
  );
  if (value) return <p className="text-xs text-emerald-600">Fiche rattachée à un produit de référence.</p>;
  if (declined || !best) return null;
  // ressemblance moyenne : proposition (le vendeur choisit)
  return (
    <div className="rounded-xl border border-primary/40 bg-primary/5 p-3 text-sm">
      <div className="flex gap-3">
        {best.image && <img src={best.image} alt="" className="h-14 w-14 shrink-0 rounded-lg object-cover" />}
        <div className="min-w-0">
          <p>Ce produit ressemble à <b>{best.title}</b>{best.brand ? ` (${best.brand})` : ""}. Est-ce exactement le même ?</p>
          {best.variants.length > 0 && <p className="mt-0.5 text-xs text-muted-foreground">Variantes existantes : {best.variants.slice(0, 6).join(", ")}</p>}
        </div>
      </div>
      <div className="mt-2 flex flex-wrap gap-2">
        <button type="button" onClick={() => { setConfirmed(true); onChange(best.ref_id); }} className="rounded-full bg-primary px-3 py-1.5 text-xs font-bold text-black">Oui, c'est le même produit</button>
        <button type="button" onClick={onDecline} className="rounded-full border border-border px-3 py-1.5 text-xs font-semibold">Non, c'est un autre produit</button>
      </div>
    </div>
  );
}
