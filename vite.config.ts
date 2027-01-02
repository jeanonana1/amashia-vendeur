import { defineConfig } from "vite";
import { tanstackStart } from "@tanstack/react-start/plugin/vite";
import react from "@vitejs/plugin-react";
import tailwindcss from "@tailwindcss/vite";
import tsconfigPaths from "vite-tsconfig-paths";
import { nitro } from "nitro/vite";

/**
 * Optimiseur d'images Vercel (/_vercel/image) : redimensionne et convertit en
 * WebP/AVIF les photos du stockage Supabase. `sizes` = largeurs de src/lib/img.ts.
 */
const nitroConfig = {
  // en-têtes de sécurité (audit S-08)
  routeRules: { '/**': { headers: {"X-Content-Type-Options": "nosniff", "Referrer-Policy": "strict-origin-when-cross-origin", "Strict-Transport-Security": "max-age=63072000; includeSubDomains; preload", "Cross-Origin-Opener-Policy": "same-origin-allow-popups", "X-Frame-Options": "DENY", "Content-Security-Policy": "frame-ancestors 'none'; base-uri 'self'; object-src 'none'; script-src 'self' 'unsafe-inline' 'unsafe-eval' blob:; worker-src 'self' blob:", "Permissions-Policy": "camera=(self), geolocation=(self), microphone=(self)"} } },
  vercel: {
    // l'agent IA (recherche web + rédaction par Claude) peut prendre plus d'une minute
    functions: { maxDuration: 300 },
    config: {
      images: {
        sizes: [64, 128, 256, 384, 640, 828, 1080, 1600],
        qualities: [75, 90],
        formats: ["image/avif", "image/webp"],
        minimumCacheTTL: 2678400,
        domains: ["oawobzuyjkcnmaorqfmh.supabase.co"],
      },
    },
  },
} as unknown as Parameters<typeof nitro>[0];

export default defineConfig({
  plugins: [
    tsconfigPaths(),
    tailwindcss(),
    tanstackStart({ server: { entry: "server" } }),
    react(),
    nitro(nitroConfig),
  ],
  server: { host: "0.0.0.0", port: 8080 },
});