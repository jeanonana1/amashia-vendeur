import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { useEffect, useMemo, useRef, useState } from "react";
import { SignupShell } from "@/components/seller/signup/SignupShell";
import { AuthSplit } from "@/components/seller/site/AuthSplit";
import { supabase } from "@/integrations/supabase/client";
import { toast } from "sonner";
import { Send, Check, FileText, Loader2, LocateFixed, Pencil } from "lucide-react";
import { IconMobileMoney as Smartphone, IconCarteBancaire as CreditCard, IconLocalisation as MapPin, IconPaiementSecurise as ShieldCheck, IconEmail as Mail, IconImporter as Upload, IconAppareilPhoto as Camera, IconFermer as X, IconBoutique as Store, IconAccueil as Home, IconHorloge as Clock } from "@/components/icons/AmachiaIcons";
import { OPEN_CITIES, isOpenCity, useCmLocations } from "@/lib/cmLocations";
import { accountHint, emailKind, signInSeller, type AccountHint } from "@/lib/sellerLogin";
import { preferredLang, setSellerLang } from "@/lib/sellerLang";
import { PasswordInput } from "@/components/ui/password-input";
import { PhoneInput } from "@/components/seller/PhoneInput";
import { cmDigits, cmPhoneError, formatCm, toE164 } from "@/lib/phone";
import { Select } from "@/components/ui/app-select";
import { InputOTP, InputOTPGroup, InputOTPSlot } from "@/components/ui/input-otp";
import { compressImage, MAX_IMAGE_BYTES } from "@/lib/imageCompress";

type SearchParams = { type?: "particulier" | "entreprise" };

export const Route = createFileRoute("/inscription_/etapes")({
  validateSearch: (s: Record<string, unknown>): SearchParams => ({
    type: s.type === "entreprise" ? "entreprise" : "particulier",
  }),
  head: () => ({
    meta: [{ title: "Création de compte vendeur — Amachia Seller" }, { name: "description", content: "Création de compte vendeur : votre espace vendeur Amachia pour gérer votre activité." }, { property: "og:title", content: "Création de compte vendeur — Amachia Seller" }, { property: "og:description", content: "Création de compte vendeur : votre espace vendeur Amachia pour gérer votre activité." }, { property: "og:type", content: "website" }, { name: "twitter:card", content: "summary" }],
  }),
  component: Page,
});


interface DocFile { name: string; dataUrl: string; }
interface DocsState {
  // particulier
  cniRecto?: DocFile;
  cniVerso?: DocFile;
  niu?: string;
  // entreprise
  rccm?: DocFile;          // Registre du Commerce
  niuDoc?: DocFile;        // Attestation NIU / contribuable
  patente?: DocFile;       // Patente / licence
  cniGerant?: DocFile;     // CNI du gérant
}

interface FormState {
  firstName: string; lastName: string; email: string; phone: string; password: string; confirm: string;
  categories: string[];
  gender: string; birthDate: string;
  country: string; city: string; language: string;
  paymentMethod: "mobile" | "card" | "";
  // mobile money
  mmOperator: string; mmNumber: string; mmHolder: string;
  // card
  cardNumber: string; cardName: string; cardExpiry: string; cardCvv: string;
  // location
  region: string; shopCity: string; neighborhood: string;
  shareLocation: boolean; latitude: number | null; longitude: number | null;
  acceptTerms: boolean; notifications: boolean;
  docs: DocsState;
}

function Page() {
  const { type } = Route.useSearch();
  const isBusiness = type === "entreprise";
  const navigate = useNavigate();
  const [step, setStep] = useState(1);
  const [loading, setLoading] = useState(false);
  // avancement de la création du compte (affiché sur le bouton) et documents déjà envoyés (pas renvoyés si on réessaie)
  const [progress, setProgress] = useState("");
  const uploadedDocs = useRef<Set<string>>(new Set());
  const [otpSent, setOtpSent] = useState(false);
  const [editEmail, setEditEmail] = useState(false);
  const [newEmail, setNewEmail] = useState("");
  const [otpState, setOtp] = useState("");
  const [existing, setExisting] = useState(false); // e-mail déjà inscrit : pas de code, connexion avec le mot de passe
  const [cooldown, setCooldown] = useState(0);
  useEffect(() => {
    if (cooldown <= 0) return;
    const t = window.setTimeout(() => setCooldown((c) => c - 1), 1000);
    return () => window.clearTimeout(t);
  }, [cooldown]);
  const [data, setData] = useState<FormState>({
    firstName: "", lastName: "", email: "", phone: "", password: "", confirm: "",
    categories: [],
    gender: "", birthDate: "",
    country: "Cameroun", city: "", language: "fr",
    paymentMethod: "",
    mmOperator: "MTN", mmNumber: "", mmHolder: "",
    cardNumber: "", cardName: "", cardExpiry: "", cardCvv: "",
    region: "", shopCity: "", neighborhood: "",
    shareLocation: false, latitude: null, longitude: null,
    acceptTerms: false, notifications: true,
    docs: {},
  });

  // langue proposée d'après le téléphone / l'ordinateur (ou le choix déjà fait)
  useEffect(() => { const l = preferredLang(); if (l !== "fr") setData((d) => ({ ...d, language: l })); }, []);
  const set = <K extends keyof FormState>(k: K, v: FormState[K]) => setData((d) => ({ ...d, [k]: v }));
  const next = () => setStep((s) => Math.min(4, s + 1));
  const back = () => (step > 1 ? setStep((s) => s - 1) : navigate({ to: "/inscription" }));

  // Geolocation in real time
  useEffect(() => {
    if (!data.shareLocation) return;
    if (!navigator.geolocation) { toast.error("Géolocalisation non supportée"); return; }
    const id = navigator.geolocation.watchPosition(
      (pos) => setData((d) => ({ ...d, latitude: pos.coords.latitude, longitude: pos.coords.longitude })),
      (err) => { toast.error("Localisation refusée: " + err.message); setData((d) => ({ ...d, shareLocation: false })); },
      { enableHighAccuracy: true, maximumAge: 5000 }
    );
    return () => navigator.geolocation.clearWatch(id);
  }, [data.shareLocation]);

  // régions, villes et quartiers de la base (les quartiers ajoutés depuis l'admin apparaissent ici)
  const loc = useCmLocations();
  const regions = loc?.regions ?? [];
  const cities = useMemo(() => (loc && data.region ? loc.citiesByRegion[data.region] ?? [] : []), [loc, data.region]);
  const quartiers = useMemo(() => (loc && data.shopCity ? loc.districtsByCity[data.shopCity] ?? [] : []), [loc, data.shopCity]);
  const allCities = useMemo(() => (loc ? Object.keys(loc.regionOfCity).sort((a, b) => (isOpenCity(a) ? 0 : 1) - (isOpenCity(b) ? 0 : 1) || a.localeCompare(b, "fr")) : OPEN_CITIES), [loc]);
  // la ville de résidence pré-remplit la localisation de la boutique
  useEffect(() => {
    if (!loc || !data.city || data.shopCity || !isOpenCity(data.city)) return;
    setData((d) => ({ ...d, region: loc.regionOfCity[d.city] ?? d.region, shopCity: d.city }));
  }, [loc, data.city]); // eslint-disable-line react-hooks/exhaustive-deps
  const [locInfoOpen, setLocInfoOpen] = useState(false);

  // Compte déjà existant : détecté dès la saisie de l'e-mail ou du numéro
  const [hint, setHint] = useState<(AccountHint & { key: string }) | null>(null);
  /** L'e-mail a déjà un compte client : proposer de l'utiliser aussi pour l'espace vendeur. */
  const [clientLink, setClientLink] = useState<{ email: string; name: string | null; key: string } | null>(null);
  const [linked, setLinked] = useState(false);
  const [hintOpen, setHintOpen] = useState(false);
  const dismissed = useRef(new Set<string>());
  useEffect(() => {
    if (step !== 1) return;
    const email = data.email.trim().toLowerCase();
    const digits = cmDigits(data.phone);
    const emailOk = /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email);
    const phoneOk = digits.length === 9 && !cmPhoneError(digits);
    if (!emailOk && !phoneOk) return;
    const t = window.setTimeout(async () => {
      const tries: [string, { email?: string; phone?: string }][] = [];
      if (emailOk) tries.push([`e:${email}`, { email }]);
      if (phoneOk) tries.push([`p:${digits}`, { phone: digits }]);
      for (const [key, q] of tries) {
        if (dismissed.current.has(key)) continue;
        if (q.email) {
          const k = await emailKind(q.email);
          if (k.exists && !k.seller) { if (!linked) setClientLink({ email: q.email, name: k.name ?? null, key }); return; }
        }
        const h = await accountHint(q);
        if (h.exists) { setHint({ ...h, key }); setHintOpen(true); return; }
      }
    }, 650);
    return () => window.clearTimeout(t);
  }, [data.email, data.phone, step, linked]);

  async function sendCode(emailOverride?: string) {
    if (!data.acceptTerms) { toast.error("Vous devez accepter les conditions"); return; }
    const fresh = !!emailOverride;
    const email = emailOverride ?? data.email;
    const resend = otpSent && !fresh;
    if (cooldown > 0 && !fresh) return;
    // adresse déjà confirmée sur le site client : aucun code n'est envoyé
    if (linked && !fresh) { setOtpSent(true); setExisting(true); return; }
    setLoading(true);
    try {
      const metadata = { account_type: type, first_name: data.firstName, last_name: data.lastName, phone: formatCm(cmDigits(data.phone)), seller_profile: buildProfile() };
      const result = resend
        ? await supabase.auth.resend({ type: "signup", email, options: { emailRedirectTo: `${window.location.origin}/connexion` } })
        : await supabase.auth.signUp({ email, password: data.password, options: { data: metadata, emailRedirectTo: `${window.location.origin}/connexion` } });
      if (result.error) {
        if (/rate limit|security purposes|seconds/i.test(result.error.message)) throw new Error("Trop de demandes d'envoi : patientez une minute avant de redemander un code.");
        throw result.error;
      }
      if ("session" in result.data && result.data.session) {
        toast.error("La confirmation email doit être activée sur votre service d’identification.");
        return;
      }
      setOtpSent(true);
      setCooldown(60);
      if (!resend && "user" in result.data && result.data.user && result.data.user.identities?.length === 0) {
        setExisting(true);
        toast.info("Cet email a déjà un compte Amachia : continuez avec votre mot de passe.");
        return;
      }
      setOtp("");
      toast.success(resend ? "Un nouveau code vient d'être envoyé." : `Le code de vérification a été envoyé à ${email}.`);
    } catch (error) {
      toast.error(error instanceof Error ? error.message : "Envoi impossible.");
    } finally { setLoading(false); }
  }

  /** Corriger l'adresse e-mail depuis la page du code : nouvelle vérification, puis nouveau code envoyé à la bonne adresse. */
  async function changeEmail() {
    const email = newEmail.trim().toLowerCase();
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) { toast.error("Adresse e-mail invalide."); return; }
    if (email === data.email.trim().toLowerCase()) { setEditEmail(false); return; }
    setLoading(true);
    const k = await emailKind(email);
    const h = k.exists && !k.seller ? { exists: false } : await accountHint({ email });
    setLoading(false);
    if (k.exists && !k.seller) { setClientLink({ email, name: k.name ?? null, key: `e:${email}` }); return; }
    if (h.exists) {
      toast.error("Cette adresse e-mail est déjà utilisée par un compte Amachia.");
      setHint({ ...h, key: `e:${email}` }); setHintOpen(true); return;
    }
    set("email", email);
    setEditEmail(false); setExisting(false); setOtp(""); setCooldown(0);
    if (otpSent) await sendCode(email);
    else toast.success("Adresse e-mail modifiée.");
  }

  function buildProfile() {
    return {
      account_type: type,
      first_name: data.firstName, last_name: data.lastName, phone: formatCm(cmDigits(data.phone)),
      category: data.categories[0] || null,
      categories: data.categories,
      niu: data.docs.niu || null,
      gender: data.gender || null,
      birth_date: data.birthDate || null,
      country: data.country, city: data.city, language: data.language,
      payment_method: data.paymentMethod || null,
      shop_address: data.latitude && data.longitude ? `${data.latitude},${data.longitude}` : null,
      neighborhood: data.neighborhood,
      region: data.region,
      share_location: data.shareLocation,
    };
  }

  async function verifyCode(code?: string) {
    if (loading) return;
    const otp = code ?? otpState;
    setLoading(true);
    setProgress("Vérification du code…");
    const profile = buildProfile();
    try {
      // code à 6 chiffres reçu par e-mail (sinon : compte déjà existant ou lien déjà cliqué → mot de passe)
      let verified = false;
      if (!existing && otp.length === 6) {
        const { error: otpError } = await supabase.auth.verifyOtp({ email: data.email, token: otp, type: "signup" });
        if (!otpError) verified = true;
        else if (!/expired|invalid/i.test(otpError.message)) throw otpError;
      }
      const { error: signInError } = verified ? { error: null } : await supabase.auth.signInWithPassword({ email: data.email, password: data.password });
      if (signInError) {
        if (/not confirmed/i.test(signInError.message)) {
          throw new Error(otp.length === 6 ? "Code incorrect ou expiré. Vérifiez le dernier e-mail reçu ou demandez un nouveau code." : "Saisissez le code à 6 chiffres reçu par email.");
        }
        if (/invalid login credentials/i.test(signInError.message)) {
          throw new Error("Mot de passe incorrect pour ce compte. Revenez à l'étape 1 pour le corriger.");
        }
        throw signInError;
      }

      const { data: { user } } = await supabase.auth.getUser();
      if (user) {
        // Upload docs
        const docEntries: Array<[string, DocFile | undefined]> = [
          ["cni_recto", data.docs.cniRecto],
          ["cni_verso", data.docs.cniVerso],
          ["rccm", data.docs.rccm],
          ["niu_doc", data.docs.niuDoc],
          ["patente", data.docs.patente],
          ["cni_gerant", data.docs.cniGerant],
        ];
        // documents envoyés un par un, avec une limite de temps : la page ne reste jamais bloquée sans message
        const todo = docEntries.filter((e): e is [string, DocFile] => !!e[1] && !uploadedDocs.current.has(e[0]));
        let n = 0;
        for (const [docType, file] of todo) {
          n++;
          setProgress(`Envoi des documents ${n}/${todo.length}…`);
          const blob = await (await fetch(file.dataUrl)).blob();
          const ext = file.name.split(".").pop() || "jpg";
          const path = `${user.id}/${docType}-${Date.now()}.${ext}`;
          let upErr: unknown = null;
          for (let attempt = 0; attempt < 2; attempt++) {
            const res = await withTimeout(supabase.storage.from("seller-documents").upload(path, blob, { upsert: true, contentType: blob.type || undefined }), 60_000).catch((err: unknown) => ({ error: err }));
            upErr = res.error;
            if (!upErr) break;
          }
          if (upErr) throw new Error("L'envoi de vos documents n'a pas abouti (connexion trop lente). Vérifiez votre connexion puis appuyez à nouveau sur « Valider le code ».");
          await supabase.from("seller_documents").insert({ user_id: user.id, doc_type: docType, file_url: path });
          uploadedDocs.current.add(docType);
        }

        setProgress("Création de votre boutique…");
        const { error: profileError } = await withTimeout(supabase.from("seller_profiles").upsert({ id: user.id, ...profile } as never), 30_000);
        if (profileError) throw profileError;
      }
    } catch (e) {
      console.error(e);
      toast.error(e instanceof Error ? e.message : "Création du compte impossible");
      return;
    } finally {
      setLoading(false);
      setProgress("");
    }
    toast.success("E-mail vérifié : créez maintenant votre boutique");
    navigate({ to: "/inscription/boutique" as never, replace: true });
  }



  return (
    <AuthSplit wide>
        <SignupShell step={step} onBack={back}>
          {/* STEP 1 */}
          {step === 1 && (
            <div className="space-y-5 animate-fade-up">
              <h2 className="text-2xl font-extrabold mb-4">Informations de base</h2>
              <div className="grid md:grid-cols-2 gap-4">
                <Field label="Prénom *"><input value={data.firstName} onChange={(e) => set("firstName", e.target.value)} className={inputCls} /></Field>
                <Field label="Nom *"><input value={data.lastName} onChange={(e) => set("lastName", e.target.value)} className={inputCls} /></Field>
              </div>
              <Field label="Adresse email *"><input type="email" value={data.email} onChange={(e) => set("email", e.target.value)} className={inputCls} /></Field>
              <Field label="Numéro de téléphone *"><PhoneInput required value={data.phone} onChange={(v) => set("phone", v)} className={inputCls} /></Field>
              <Field label="Mot de passe *"><PasswordInput value={data.password} onChange={(e) => set("password", e.target.value)} className={inputCls} /></Field>
              <Field label="Confirmer le mot de passe *"><PasswordInput value={data.confirm} onChange={(e) => set("confirm", e.target.value)} className={inputCls} /></Field>
              <button onClick={() => {
                if (!data.firstName || !data.lastName || !data.email || !data.phone || !data.password) return toast.error("Veuillez remplir tous les champs");
                { const pe = cmPhoneError(cmDigits(data.phone)); if (pe) return toast.error(pe); }
                if (data.password.length < 6) return toast.error("Mot de passe trop court (min 6)");
                if (data.password !== data.confirm) return toast.error("Les mots de passe ne correspondent pas");
                void (async () => {
                  // e-mail ou numéro déjà utilisé : on ne peut pas créer un 2e compte, on propose de se connecter
                  for (const [key, q] of [[`e:${data.email.trim().toLowerCase()}`, { email: data.email.trim().toLowerCase() }], [`p:${cmDigits(data.phone)}`, { phone: cmDigits(data.phone) }]] as const) {
                    const h = await accountHint(q);
                    if (h.exists) {
                      toast.error(h.via === "phone" ? "Ce numéro de téléphone est déjà utilisé par un compte Amachia." : "Cette adresse e-mail est déjà utilisée par un compte Amachia.");
                      setHint({ ...h, key }); setHintOpen(true); return;
                    }
                  }
                  next();
                })();
              }} className={ctaCls}>Continuer</button>
            </div>
          )}

          {/* STEP 2 — Détails personnels (les catégories sont déduites automatiquement des produits) */}
          {step === 2 && (
            <div className="space-y-5 animate-fade-up">
              <h2 className="text-2xl font-extrabold mb-2">Détails personnels</h2>
              <Field label="Genre *">
                <div className="grid grid-cols-2 gap-2">
                  {["Homme", "Femme"].map((g) => (
                    <button key={g} type="button" onClick={() => set("gender", g)} className={`flex items-center justify-center gap-2 rounded-xl border py-3 text-sm font-semibold transition ${data.gender === g ? "border-primary bg-primary/15 text-primary" : "border-border bg-background hover:border-primary/50"}`}>
                      <span className={`grid h-4 w-4 place-items-center rounded-full border-2 ${data.gender === g ? "border-primary" : "border-muted-foreground/40"}`}>{data.gender === g && <span className="h-2 w-2 rounded-full bg-primary" />}</span>{g}
                    </button>
                  ))}
                </div>
              </Field>
              <Field label="Date de naissance *"><BirthDate value={data.birthDate} onChange={(v) => set("birthDate", v)} /></Field>
              <div className="grid md:grid-cols-2 gap-4">
                <Field label="Pays *">
                  <Select title="Pays" value={data.country} onChange={(e) => { set("country", e.target.value); set("region", ""); set("shopCity", ""); set("neighborhood", ""); }} className={inputCls}>
                    <option value="">Sélectionner</option>
                    <option value="Cameroun">Cameroun</option>
                    {["Sénégal", "Côte d'Ivoire", "Bénin", "Togo", "Gabon"].map((c) => <option key={c} value={c}>{c} — bientôt</option>)}
                  </Select>
                </Field>
                <Field label="Ville (résidence) *">
                  <Select title="Ville de résidence" value={data.city} onChange={(e) => set("city", e.target.value)} className={inputCls} disabled={data.country !== "Cameroun"}>
                    <option value="">{data.country === "Cameroun" ? "Sélectionner" : "Choisissez d'abord le Cameroun"}</option>
                    {allCities.map((c) => <option key={c} value={c} disabled={!isOpenCity(c)}>{isOpenCity(c) ? c : `${c} — non disponible`}</option>)}
                  </Select>
                </Field>
              </div>
              {data.country && data.country !== "Cameroun" && <SoonNote place={data.country} />}
              {data.city && !isOpenCity(data.city) && <SoonNote place={data.city} />}
              <Field label="Langue préférée">
                <Select title="Langue préférée" value={data.language} onChange={(e) => { set("language", e.target.value); setSellerLang(e.target.value === "en" ? "en" : "fr"); }} className={inputCls}>
                  <option value="fr">Français</option><option value="en">English</option>
                </Select>
              </Field>
              <NavBtns back={back} next={() => {
                if (!data.gender) return toast.error("Sélectionnez votre genre");
                if (!data.birthDate) return toast.error("Indiquez votre date de naissance complète");
                { const age = (Date.now() - new Date(data.birthDate).getTime()) / (365.25 * 864e5); if (age < 18) return toast.error("Vous devez avoir au moins 18 ans pour ouvrir une boutique"); }
                if (!data.country || !data.city) return toast.error("Pays et ville requis");
                if (data.country !== "Cameroun" || !isOpenCity(data.city)) return toast.error("Pour le moment, Amachia accepte uniquement les vendeurs de Yaoundé et de Douala");
                next();
              }} />
            </div>
          )}

          {/* STEP 3 — Documents */}
          {step === 3 && (
            <div className="space-y-5 animate-fade-up">
              <h2 className="text-2xl font-extrabold flex items-center gap-2"><FileText className="text-primary" /> Documents officiels</h2>
              <p className="text-sm text-muted-foreground">{isBusiness ? "Téléversez les documents officiels de votre entreprise." : "Téléversez votre Carte Nationale d'Identité (CNI)."}</p>

              {!isBusiness ? (
                <>
                  <DocUpload label="CNI - Recto *" file={data.docs.cniRecto} onFile={(f) => setData((d) => ({ ...d, docs: { ...d.docs, cniRecto: f } }))} />
                  <DocUpload label="CNI - Verso *" file={data.docs.cniVerso} onFile={(f) => setData((d) => ({ ...d, docs: { ...d.docs, cniVerso: f } }))} />
                  <Field label="Numéro NIU (optionnel)">
                    <input value={data.docs.niu || ""} onChange={(e) => setData((d) => ({ ...d, docs: { ...d.docs, niu: e.target.value } }))} placeholder="Ex: P123456789X" className={inputCls} />
                  </Field>
                </>
              ) : (
                <>
                  <DocUpload label="Registre du Commerce (RCCM) *" file={data.docs.rccm} onFile={(f) => setData((d) => ({ ...d, docs: { ...d.docs, rccm: f } }))} />
                  <DocUpload label="Attestation NIU (Numéro Identifiant Unique) *" file={data.docs.niuDoc} onFile={(f) => setData((d) => ({ ...d, docs: { ...d.docs, niuDoc: f } }))} />
                  <DocUpload label="Patente / Licence d'exploitation" file={data.docs.patente} onFile={(f) => setData((d) => ({ ...d, docs: { ...d.docs, patente: f } }))} />
                  <DocUpload label="CNI du gérant *" file={data.docs.cniGerant} onFile={(f) => setData((d) => ({ ...d, docs: { ...d.docs, cniGerant: f } }))} />
                </>
              )}

              <NavBtns back={back} next={() => {
                if (!isBusiness && (!data.docs.cniRecto || !data.docs.cniVerso)) return toast.error("Le recto et le verso de la CNI sont obligatoires");
                if (isBusiness && (!data.docs.rccm || !data.docs.niuDoc || !data.docs.cniGerant)) return toast.error("RCCM, NIU et CNI du gérant requis");
                next();
              }} />
            </div>
          )}

          {/* STEP 4 — Vérification de l'e-mail */}
          {step === 4 && (
            <div className="space-y-5 animate-fade-up">
              <h2 className="text-2xl font-extrabold flex items-center gap-2"><ShieldCheck className="text-primary" /> Vérification et sécurité</h2>
              <div className="bg-background border border-border rounded-2xl p-5">
                <div className="flex items-center gap-3 mb-4">
                  <div className="w-10 h-10 rounded-xl bg-primary/15 grid place-items-center"><Mail className="text-primary" size={18} /></div>
                  <div>
                    <p className="font-bold text-sm">Vérification par email</p>
                    <p className="text-xs text-muted-foreground break-all">Un code à 6 chiffres {otpSent ? "a été envoyé" : "sera envoyé"} à <span className="text-primary font-semibold">{data.email}</span></p>
                    {!editEmail && (
                      <button type="button" onClick={() => { setNewEmail(data.email); setEditEmail(true); }} disabled={loading}
                        className="mt-1 inline-flex items-center gap-1 text-xs font-semibold text-primary hover:underline disabled:opacity-50">
                        <Pencil size={12} /> Modifier l'adresse e-mail
                      </button>
                    )}
                  </div>
                </div>
                {editEmail && (
                  <div className="mb-4 space-y-2 rounded-xl border border-primary/40 bg-primary/5 p-3">
                    <label className="block text-sm font-semibold" htmlFor="new-email">Nouvelle adresse e-mail</label>
                    <input id="new-email" type="email" inputMode="email" autoComplete="email" value={newEmail} autoFocus
                      onChange={(e) => setNewEmail(e.target.value)} onKeyDown={(e) => { if (e.key === "Enter") void changeEmail(); }} className={inputCls} />
                    <p className="text-xs text-muted-foreground">{otpSent ? "Un nouveau code sera envoyé à cette adresse ; l'ancien code ne sera plus valable." : "Le code sera envoyé à cette adresse."}</p>
                    <div className="grid grid-cols-2 gap-2">
                      <button type="button" onClick={() => setEditEmail(false)} className="rounded-full bg-secondary py-2.5 text-sm font-semibold">Annuler</button>
                      <button type="button" onClick={() => void changeEmail()} disabled={loading} className="flex items-center justify-center gap-1.5 rounded-full bg-primary py-2.5 text-sm font-semibold text-black disabled:opacity-50">
                        {loading ? <Loader2 size={15} className="animate-spin" /> : <Check size={15} />} {otpSent ? "Enregistrer et renvoyer" : "Enregistrer"}
                      </button>
                    </div>
                  </div>
                )}
                {!otpSent ? (
                  <button onClick={() => void sendCode()} disabled={loading || !data.acceptTerms || editEmail} className="w-full py-3 rounded-full bg-primary text-black font-semibold hover:brightness-95 transition flex items-center justify-center gap-2 disabled:opacity-50">
                    <Send size={16} /> {loading ? "Envoi..." : "Recevoir mon code"}
                  </button>
                ) : linked ? (
                  <p className="text-sm">Votre adresse e-mail est déjà confirmée (compte client Amachia) : aucun code ne vous est envoyé. Cliquez sur <span className="font-semibold">« Continuer »</span> pour terminer votre inscription vendeur.</p>
                ) : existing ? (
                  <p className="text-sm">Cette adresse a déjà un compte Amachia. Cliquez sur <span className="font-semibold">« Continuer »</span> pour vous connecter avec votre mot de passe.</p>
                ) : (
                  <div className="space-y-4 text-sm">
                    <p>📩 Saisissez le code reçu par email (pensez à vérifier les spams et l'onglet Promotions).</p>
                    <div className="flex justify-center">
                      <InputOTP maxLength={6} value={otpState} onChange={(v) => setOtp(v.replace(/\D/g, ""))} inputMode="numeric" autoFocus
                        onComplete={(v: string) => { if (/^\d{6}$/.test(v) && !loading) void verifyCode(v); }}>
                        <InputOTPGroup>
                          {[0, 1, 2, 3, 4, 5].map((i) => <InputOTPSlot key={i} index={i} className="w-11 h-12 text-lg font-bold" />)}
                        </InputOTPGroup>
                      </InputOTP>
                    </div>
                    <div className="text-center">
                      <button onClick={() => void sendCode()} disabled={loading || cooldown > 0} className="text-sm text-primary hover:underline disabled:opacity-60 disabled:no-underline">
                        {cooldown > 0 ? `Renvoyer un code dans ${cooldown} s` : "Renvoyer un code"}
                      </button>
                    </div>
                  </div>
                )}
              </div>
              <label className="flex items-start gap-3 text-sm cursor-pointer">
                <input type="checkbox" checked={data.acceptTerms} onChange={(e) => set("acceptTerms", e.target.checked)} className="mt-1 accent-primary" />
                <span>J'accepte les <a href="https://amachia.com/legal/terms" target="_blank" rel="noreferrer" className="text-primary underline">conditions d'utilisation</a> et la <a href="https://amachia.com/legal/privacy" target="_blank" rel="noreferrer" className="text-primary underline">politique de confidentialité</a></span>
              </label>
              <label className="flex items-start gap-3 text-sm cursor-pointer">
                <input type="checkbox" checked={data.notifications} onChange={(e) => set("notifications", e.target.checked)} className="mt-1 accent-primary" />
                <span>Recevoir des notifications sur les offres et nouveautés</span>
              </label>
              <NavBtns back={back} next={() => void verifyCode()} disabled={!otpSent || loading || (!existing && otpState.length !== 6)} nextLabel={loading ? (progress || "Vérification...") : existing ? "Continuer" : "Valider le code"} />
            </div>
          )}

        </SignupShell>
        {hint && hintOpen && (
          <ExistingAccountModal hint={hint} email={data.email.trim()} phone={cmDigits(data.phone)} password={data.password}
            onClose={() => { dismissed.current.add(hint.key); setHintOpen(false); }}
            onLogged={() => navigate({ to: "/dashboard", replace: true })} />
        )}
        {clientLink && (
          <LinkClientModal email={clientLink.email} name={clientLink.name} typedPassword={data.password}
            onOtherEmail={() => { dismissed.current.add(clientLink.key); setClientLink(null); set("email", ""); setEditEmail(false); window.setTimeout(() => (document.querySelector('input[type="email"]') as HTMLInputElement | null)?.focus(), 50); }}
            onClose={() => { dismissed.current.add(clientLink.key); setClientLink(null); }}
            onLinked={(pw) => {
              set("email", clientLink.email); set("password", pw);
              setLinked(true); setExisting(true); setOtpSent(true); setEditEmail(false); setClientLink(null);
              toast.success("C'est noté : votre compte client servira aussi d'espace vendeur. Continuez votre inscription.");
            }} />
        )}
        {locInfoOpen && (
          <LocationInfoModal onCancel={() => setLocInfoOpen(false)} onConfirm={() => { setLocInfoOpen(false); set("shareLocation", true); }} />
        )}
    </AuthSplit>
  );
}

const inputCls = "w-full bg-background border border-border rounded-xl px-4 py-4 text-base sm:py-3 sm:text-sm focus:outline-none focus:border-primary disabled:opacity-50";
const ctaCls = "cta-sweep w-full py-3.5 rounded-full bg-gradient-primary text-black font-semibold shadow-elegant hover:shadow-glow transition";

function Field({ label, children }: { label: string; children: React.ReactNode }) {
  return <div><label className="block text-base font-semibold mb-2 sm:text-sm sm:font-medium">{label}</label>{children}</div>;
}

function NavBtns({ back, next, disabled, nextLabel = "Continuer" }: { back: () => void; next: () => void; disabled?: boolean; nextLabel?: string }) {
  return (
    <div className="grid grid-cols-2 gap-3 pt-2">
      <button onClick={back} className="py-4 text-base sm:py-3.5 sm:text-sm rounded-full bg-secondary text-foreground font-semibold hover:opacity-90 transition">Précédent</button>
      <button onClick={next} disabled={disabled} className="cta-sweep py-4 text-base sm:py-3.5 sm:text-sm rounded-full bg-gradient-primary text-black font-semibold shadow-elegant hover:shadow-glow transition disabled:opacity-50 disabled:cursor-not-allowed">{nextLabel}</button>
    </div>
  );
}

function PayCard({ active, onClick, icon, title, subtitle }: { active: boolean; onClick: () => void; icon: React.ReactNode; title: string; subtitle: string }) {
  return (
    <button onClick={onClick} className={`text-left p-5 rounded-2xl border-2 transition ${active ? "border-primary bg-primary/10" : "border-border bg-background hover:border-primary/50"}`}>
      <div className="w-10 h-10 rounded-xl bg-secondary grid place-items-center mb-3">{icon}</div>
      <p className="font-bold">{title}</p>
      <p className="text-xs text-muted-foreground">{subtitle}</p>
    </button>
  );
}

function DocUpload({ label, file, onFile }: { label: string; file?: DocFile; onFile: (f: DocFile | undefined) => void }) {
  const galleryRef = useRef<HTMLInputElement>(null);
  const cameraRef = useRef<HTMLInputElement>(null);
  async function handle(original: File | undefined) {
    if (!original) return;
    const isImage = original.type.startsWith("image/");
    if (original.size > (isImage ? MAX_IMAGE_BYTES : 5 * 1024 * 1024)) { toast.error(isImage ? "Photo trop lourde (20 Mo maximum)" : "Fichier trop volumineux (5 Mo maximum)"); return; }
    // photo de téléphone (3 à 15 Mo) réduite à quelques centaines de Ko, texte de la pièce toujours lisible
    const f = isImage ? await compressImage(original, 2000, 0.85) : original;
    const reader = new FileReader();
    reader.onload = () => onFile({ name: f.name, dataUrl: reader.result as string });
    reader.readAsDataURL(f);
  }
  return (
    <div className="min-w-0">
      <label className="block text-sm font-medium mb-2">{label}</label>
      {file ? (
        <div className="flex w-full min-w-0 max-w-full items-center gap-3 overflow-hidden rounded-xl border border-border bg-background p-3">
          {file.dataUrl.startsWith("data:image") ? (
            <img src={file.dataUrl} alt="" className="block h-16 w-16 min-w-16 max-w-16 shrink-0 rounded-lg bg-white object-cover" />
          ) : (
            <div className="grid h-16 w-16 shrink-0 place-items-center rounded-lg bg-secondary"><FileText size={20} /></div>
          )}
          <div className="flex-1 min-w-0">
            <p className="text-sm font-semibold truncate [overflow-wrap:anywhere]" title={file.name}>{file.name}</p>
            <p className="text-xs text-emerald-400">✓ Prêt à être téléversé</p>
          </div>
          <button type="button" onClick={() => onFile(undefined)} aria-label="Retirer" className="w-8 h-8 shrink-0 grid place-items-center rounded-lg hover:bg-destructive/20 text-destructive"><X size={14} /></button>
        </div>
      ) : (
        <div className="grid grid-cols-2 gap-2">
          <button type="button" onClick={() => galleryRef.current?.click()} className="py-3 rounded-xl border border-dashed border-border hover:border-primary text-sm flex items-center justify-center gap-2">
            <Upload size={16} /> Galerie
          </button>
          <button type="button" onClick={() => cameraRef.current?.click()} className="py-3 rounded-xl border border-dashed border-border hover:border-primary text-sm flex items-center justify-center gap-2">
            <Camera size={16} /> Photo
          </button>
        </div>
      )}
      <input ref={galleryRef} type="file" accept="image/*,application/pdf" hidden onChange={(e) => handle(e.target.files?.[0])} />
      <input ref={cameraRef} type="file" accept="image/*" capture="environment" hidden onChange={(e) => handle(e.target.files?.[0])} />
    </div>
  );
}

const dateCls = "w-full bg-background border border-border rounded-xl px-2.5 py-3 text-sm focus:outline-none focus:border-primary sm:px-3";
const MONTHS = ["Janvier", "Février", "Mars", "Avril", "Mai", "Juin", "Juillet", "Août", "Septembre", "Octobre", "Novembre", "Décembre"];

/** Date de naissance en trois menus Amachia : jour, mois, année. */
function BirthDate({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const [y0, m0, d0] = value ? value.split("-") : ["", "", ""];
  const [parts, setParts] = useState({ d: d0 ? String(Number(d0)) : "", m: m0 ? String(Number(m0)) : "", y: y0 || "" });
  const thisYear = new Date().getFullYear();
  const years = Array.from({ length: 80 }, (_, i) => String(thisYear - 18 - i));
  const daysIn = parts.m && parts.y ? new Date(Number(parts.y), Number(parts.m), 0).getDate() : 31;
  const update = (p: typeof parts) => {
    if (p.d && Number(p.d) > (p.m && p.y ? new Date(Number(p.y), Number(p.m), 0).getDate() : 31)) p = { ...p, d: "" };
    setParts(p);
    onChange(p.d && p.m && p.y ? `${p.y}-${p.m.padStart(2, "0")}-${p.d.padStart(2, "0")}` : "");
  };
  return (
    <div className="grid grid-cols-[0.85fr_1.5fr_1.1fr] gap-1.5 sm:gap-2">
      <Select title="Jour de naissance" value={parts.d} onChange={(e) => update({ ...parts, d: e.target.value })} className={dateCls}>
        <option value="">Jour</option>
        {Array.from({ length: daysIn }, (_, i) => String(i + 1)).map((d) => <option key={d} value={d}>{d}</option>)}
      </Select>
      <Select title="Mois de naissance" value={parts.m} onChange={(e) => update({ ...parts, m: e.target.value })} className={dateCls}>
        <option value="">Mois</option>
        {MONTHS.map((m, i) => <option key={m} value={String(i + 1)}>{m}</option>)}
      </Select>
      <Select title="Année de naissance" value={parts.y} onChange={(e) => update({ ...parts, y: e.target.value })} className={dateCls}>
        <option value="">Année</option>
        {years.map((y) => <option key={y} value={y}>{y}</option>)}
      </Select>
    </div>
  );
}

function SoonNote({ place }: { place: string }) {
  return (
    <div className="flex items-start gap-3 rounded-xl border border-primary/30 bg-primary/10 p-3.5 text-sm">
      <Clock size={18} className="mt-0.5 shrink-0 text-primary" />
      <p><b>Amachia arrive bientôt {/^(la|le|les) /i.test(place) ? "dans" : "à"} {place} !</b><br /><span className="text-muted-foreground">Pour le moment, nous accueillons uniquement les vendeurs de <b className="text-foreground">Yaoundé</b> et de <b className="text-foreground">Douala</b>.</span></p>
    </div>
  );
}

/** Compte déjà existant : nom du titulaire + connexion directe. */
function ExistingAccountModal({ hint, email, phone, password, onClose, onLogged }: { hint: AccountHint; email: string; phone: string; password: string; onClose: () => void; onLogged: () => void }) {
  const [pwd, setPwd] = useState(password);
  const [busy, setBusy] = useState(false);
  const initials = (hint.name || "A").split(/\s+/).map((w) => w[0]).join("").slice(0, 2).toUpperCase();
  async function login() {
    if (!pwd) return toast.error("Entrez votre mot de passe");
    setBusy(true);
    const err = hint.via === "phone" ? await signInSeller({ phone, password: pwd }) : await signInSeller({ email, password: pwd });
    setBusy(false);
    if (err) return toast.error(err);
    toast.success(`Bon retour ${hint.name?.split(" ")[0] ?? ""} !`);
    onLogged();
  }
  return (
    <div className="fixed inset-0 z-[200] flex items-end justify-center bg-black/60 backdrop-blur-sm sm:items-center sm:p-4" onClick={onClose}>
      <div className="app-select-sheet w-full max-w-md rounded-t-3xl border border-border bg-card p-6 pb-[max(1.5rem,env(safe-area-inset-bottom))] shadow-2xl sm:rounded-3xl" onClick={(e) => e.stopPropagation()}>
        <div className="flex items-center gap-4">
          <span className="grid h-14 w-14 shrink-0 place-items-center rounded-2xl bg-primary text-lg font-extrabold text-black">{initials}</span>
          <div className="min-w-0">
            <p className="text-xs text-muted-foreground">Vous avez déjà un compte vendeur</p>
            <p className="truncate text-xl font-extrabold">Bonjour {hint.name || ""} 👋</p>
          </div>
        </div>
        <p className="mt-4 text-sm text-muted-foreground">Un compte Amachia existe déjà avec {hint.via === "phone" ? "ce numéro de téléphone" : "cette adresse e-mail"}. Connectez-vous directement :</p>
        <div className="mt-4"><PasswordInput value={pwd} onChange={(e) => setPwd(e.target.value)} placeholder="Votre mot de passe" className={inputCls} onKeyDown={(e) => { if (e.key === "Enter") void login(); }} /></div>
        <button onClick={() => void login()} disabled={busy} className="cta-sweep mt-3 flex h-12 w-full items-center justify-center gap-2 rounded-full bg-primary font-bold text-black disabled:opacity-60">{busy ? <Loader2 size={16} className="animate-spin" /> : null}Me connecter</button>
        <div className="mt-3 flex items-center justify-between text-xs">
          <a href="/connexion" className="font-semibold text-primary hover:underline">Mot de passe oublié ?</a>
          <button onClick={onClose} className="text-muted-foreground hover:text-foreground">Ce n'est pas moi</button>
        </div>
      </div>
    </div>
  );
}

/**
 * L'adresse a déjà un compte client : la même adresse peut servir à l'espace vendeur.
 * Même mot de passe, ou un nouveau (il remplace celui des deux espaces : c'est un seul compte Amachia).
 * L'adresse étant déjà confirmée, aucun code n'est envoyé.
 */
function LinkClientModal({ email, name, typedPassword, onOtherEmail, onClose, onLinked }: { email: string; name: string | null; typedPassword: string; onOtherEmail: () => void; onClose: () => void; onLinked: (password: string) => void }) {
  const [step, setStep] = useState<"ask" | "password">("ask");
  const [mode, setMode] = useState<"same" | "new">("same");
  const [current, setCurrent] = useState(typedPassword);
  const [next, setNext] = useState("");
  const [busy, setBusy] = useState(false);
  const choose = (m: "same" | "new") => { setMode(m); if (m === "new") { setCurrent(""); setNext(typedPassword); } else { setCurrent(typedPassword); setNext(""); } };
  async function confirm() {
    if (!current) return toast.error("Entrez le mot de passe de votre compte client.");
    if (mode === "new" && next.length < 8) return toast.error("Le nouveau mot de passe doit contenir au moins 8 caractères.");
    setBusy(true);
    try {
      const { error } = await supabase.auth.signInWithPassword({ email, password: current });
      if (error) return toast.error(/invalid login credentials/i.test(error.message) ? "Mot de passe du compte client incorrect." : "Connexion impossible pour le moment. Réessayez.");
      if (mode === "new") {
        const { error: upErr } = await supabase.auth.updateUser({ password: next });
        if (upErr) { await supabase.auth.signOut({ scope: "local" }); return toast.error(/weak|pwned/i.test(upErr.message) ? "Ce mot de passe est trop courant. Choisissez-en un plus original." : /different from the old/i.test(upErr.message) ? "Le nouveau mot de passe doit être différent de l'ancien." : "Le mot de passe n'a pas pu être changé. Réessayez."); }
      }
      // la connexion définitive se fait à la fin de l'inscription
      await supabase.auth.signOut({ scope: "local" });
      onLinked(mode === "new" ? next : current);
    } finally { setBusy(false); }
  }
  return (
    <div className="fixed inset-0 z-[200] flex items-end justify-center bg-black/60 backdrop-blur-sm sm:items-center sm:p-4" onClick={onClose}>
      <div className="app-select-sheet w-full max-w-md rounded-t-3xl border border-border bg-card p-6 pb-[max(1.5rem,env(safe-area-inset-bottom))] shadow-2xl sm:rounded-3xl" onClick={(e) => e.stopPropagation()}>
        <span className="grid h-14 w-14 place-items-center rounded-2xl bg-primary/15 text-primary"><Mail size={26} /></span>
        <h3 className="mt-4 text-xl font-extrabold">Vous avez déjà un compte client</h3>
        <p className="mt-2 text-sm text-muted-foreground">{name ? <>Bonjour {name}, l'adresse </> : <>L'adresse </>}<b className="break-all text-foreground">{email}</b> est déjà utilisée pour un compte client sur amachia.com.</p>
        {step === "ask" ? (
          <>
            <p className="mt-2 text-sm text-muted-foreground">Vous pouvez utiliser la même adresse pour votre espace vendeur, ou en choisir une autre.</p>
            <button onClick={() => setStep("password")} className="cta-sweep mt-5 h-12 w-full rounded-full bg-primary font-bold text-black">Continuer avec cette adresse e-mail</button>
            <button onClick={onOtherEmail} className="mt-2 h-12 w-full rounded-full bg-secondary font-semibold">Utiliser une autre adresse e-mail</button>
          </>
        ) : (
          <div className="mt-4 space-y-3">
            {([["same", "Garder le même mot de passe", "Celui de votre compte client."], ["new", "Choisir un nouveau mot de passe", "Il remplacera aussi celui de votre compte client (un seul compte Amachia)."]] as const).map(([m, t, d]) => (
              <label key={m} className={`flex cursor-pointer items-start gap-3 rounded-xl border p-3 text-sm ${mode === m ? "border-primary bg-primary/10" : "border-border"}`}>
                <input type="radio" name="pw-mode" checked={mode === m} onChange={() => choose(m)} className="mt-1 accent-primary" />
                <span><b>{t}</b><span className="block text-xs text-muted-foreground">{d}</span></span>
              </label>
            ))}
            <PasswordInput value={current} onChange={(e) => setCurrent(e.target.value)} placeholder={mode === "same" ? "Mot de passe de votre compte client" : "Mot de passe actuel (compte client)"} className={inputCls} />
            {mode === "new" && <PasswordInput value={next} onChange={(e) => setNext(e.target.value)} placeholder="Nouveau mot de passe (8 caractères minimum)" className={inputCls} />}
            <p className="text-xs text-muted-foreground">Votre adresse est déjà confirmée : aucun code de vérification ne vous sera envoyé.</p>
            <button onClick={() => void confirm()} disabled={busy} className="cta-sweep flex h-12 w-full items-center justify-center gap-2 rounded-full bg-primary font-bold text-black disabled:opacity-60">{busy ? <Loader2 size={16} className="animate-spin" /> : null}Valider</button>
            <div className="flex items-center justify-between text-xs">
              <a href="/connexion" className="font-semibold text-primary hover:underline">Mot de passe oublié ?</a>
              <button onClick={onOtherEmail} className="text-muted-foreground hover:text-foreground">Utiliser une autre adresse e-mail</button>
            </div>
          </div>
        )}
      </div>
    </div>
  );
}

/** Avant de partager la position : explication du lieu de récupération des colis. */
function LocationInfoModal({ onCancel, onConfirm }: { onCancel: () => void; onConfirm: () => void }) {
  return (
    <div className="fixed inset-0 z-[200] flex items-end justify-center bg-black/60 backdrop-blur-sm sm:items-center sm:p-4" onClick={onCancel}>
      <div className="app-select-sheet w-full max-w-md rounded-t-3xl border border-border bg-card p-6 pb-[max(1.5rem,env(safe-area-inset-bottom))] shadow-2xl sm:rounded-3xl" onClick={(e) => e.stopPropagation()}>
        <span className="grid h-14 w-14 place-items-center rounded-2xl bg-primary/15 text-primary"><MapPin size={26} /></span>
        <h3 className="mt-4 text-xl font-extrabold">Où sont vos produits ?</h3>
        <p className="mt-2 text-sm text-muted-foreground">Votre position GPS sera l'adresse où <b className="text-foreground">le livreur Amachia viendra récupérer vos colis</b>.</p>
        <div className="mt-4 grid gap-2">
          <p className="flex items-center gap-3 rounded-xl bg-secondary/60 p-3 text-sm"><Store size={18} className="shrink-0 text-primary" /><span>Soyez dans votre <b>boutique</b>…</span></p>
          <p className="flex items-center gap-3 rounded-xl bg-secondary/60 p-3 text-sm"><Home size={18} className="shrink-0 text-primary" /><span>… ou <b>chez vous</b>, si vos produits y sont stockés.</span></p>
        </div>
        <p className="mt-3 text-xs text-muted-foreground">Si vous n'êtes pas sur place maintenant, choisissez « Plus tard » : vous pourrez l'enregistrer depuis votre espace vendeur.</p>
        <div className="mt-5 grid grid-cols-2 gap-2">
          <button onClick={onCancel} className="h-12 rounded-full bg-secondary font-semibold">Plus tard</button>
          <button onClick={onConfirm} className="cta-sweep h-12 rounded-full bg-primary font-bold text-black">J'y suis, partager</button>
        </div>
      </div>
    </div>
  );
}

/** Échoue au bout de `ms` millisecondes au lieu d'attendre indéfiniment (réseau mobile coupé). */
function withTimeout<T>(p: PromiseLike<T>, ms: number): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const t = setTimeout(() => reject(new Error("La connexion est trop lente. Vérifiez votre réseau puis réessayez.")), ms);
    Promise.resolve(p).then((v) => { clearTimeout(t); resolve(v); }, (e) => { clearTimeout(t); reject(e); });
  });
}
