import { execSync } from "node:child_process";

import { defineConfig, devices } from "@playwright/test";

/**
 * Tests de bout en bout (E2E) : un vrai navigateur pilote l'app, branchée sur
 * le Supabase LOCAL (`supabase start`), jamais sur la prod.
 *
 * Les URL et clés viennent de `supabase status` : ce sont les valeurs de
 * démonstration de la stack locale, identiques sur toutes les machines. Elles
 * sont calculées une fois ici et passées aux workers par l'environnement.
 */
if (!process.env.E2E_SUPABASE_URL) {
  const status = JSON.parse(
    execSync("supabase status -o json", { stdio: ["ignore", "pipe", "ignore"] }).toString(),
  ) as Record<string, string>;
  process.env.E2E_SUPABASE_URL = status.API_URL;
  process.env.E2E_SUPABASE_ANON_KEY = status.ANON_KEY;
  process.env.E2E_SUPABASE_SERVICE_ROLE_KEY = status.SERVICE_ROLE_KEY;
  process.env.E2E_MAILPIT_URL = status.MAILPIT_URL;
}

// Garde-fou : les tests créent des comptes et des matchs.
const supabaseHost = new URL(process.env.E2E_SUPABASE_URL!).hostname;
if (!["127.0.0.1", "localhost"].includes(supabaseHost)) {
  throw new Error(`E2E refusés : Supabase n'est pas local (${supabaseHost}).`);
}

const PORT = 3100;
const isCI = Boolean(process.env.CI);

export default defineConfig({
  testDir: "./e2e",
  globalSetup: "./e2e/global-setup.ts",
  fullyParallel: true,
  forbidOnly: isCI,
  // Une relance en CI absorbe un aléa réseau ; un test qui échoue deux fois
  // est un vrai échec (et la trace du second essai est conservée).
  retries: isCI ? 1 : 0,
  reporter: isCI ? [["github"], ["html", { open: "never" }]] : [["list"], ["html", { open: "never" }]],
  timeout: 30_000,
  use: {
    baseURL: `http://127.0.0.1:${PORT}`,
    locale: "fr-FR",
    trace: "retain-on-failure",
    screenshot: "only-on-failure",
  },
  // L'app est d'abord pensée pour le mobile : chaque parcours tourne sur un
  // écran de téléphone et sur un écran de bureau.
  projects: [
    { name: "mobile", use: { ...devices["Pixel 7"] } },
    { name: "desktop", use: { ...devices["Desktop Chrome"] } },
  ],
  // Build de production, comme sur Vercel. Les variables passées ici priment
  // sur celles de .env.local (qui pointent vers la prod).
  webServer: {
    command: `npm run build && npx next start -p ${PORT}`,
    url: `http://127.0.0.1:${PORT}`,
    reuseExistingServer: !isCI,
    timeout: 180_000,
    env: {
      NEXT_PUBLIC_SUPABASE_URL: process.env.E2E_SUPABASE_URL!,
      NEXT_PUBLIC_SUPABASE_ANON_KEY: process.env.E2E_SUPABASE_ANON_KEY!,
    },
  },
});
