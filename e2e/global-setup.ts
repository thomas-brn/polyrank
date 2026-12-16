import { randomBytes } from "node:crypto";

/**
 * Attend que l'auth locale envoie NOS modèles de mail (avec le code OTP).
 *
 * Juste après `supabase start`, le service d'auth répond déjà mais charge
 * les modèles personnalisés quelques secondes plus tard : entre-temps, il
 * envoie son modèle par défaut (« Your sign-in link »), qui contient un lien
 * et pas de code à 6 chiffres. Sans cette attente, les tests lancés juste
 * après le démarrage (le cas du CI) échouent au hasard.
 *
 * Sonde : on demande un code pour une adresse jetable et on regarde le sujet
 * du mail reçu, avec des pauses croissantes (la limite de l'auth locale est de
 * 30 demandes par 5 minutes, partagée avec les tests).
 */
export default async function globalSetup() {
  const api = process.env.E2E_SUPABASE_URL!;
  const anonKey = process.env.E2E_SUPABASE_ANON_KEY!;
  const mailpit = process.env.E2E_MAILPIT_URL!;
  const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

  for (let attempt = 1; attempt <= 10; attempt++) {
    const email = `sonde-${randomBytes(4).toString("hex")}@test.local`;
    await fetch(`${api}/auth/v1/otp`, {
      method: "POST",
      headers: { apikey: anonKey, "Content-Type": "application/json" },
      body: JSON.stringify({ email, create_user: true }),
    });
    await sleep(500);
    const search = await fetch(
      `${mailpit}/api/v1/search?query=${encodeURIComponent(`to:"${email}"`)}`,
    ).then((r) => r.json());
    if (search.messages?.[0]?.Subject === "Ton code PolyRank") return;
    await sleep(attempt * 1000);
  }
  throw new Error("L'auth locale n'envoie pas le modèle de mail avec le code OTP (supabase/templates/otp.html).");
}
