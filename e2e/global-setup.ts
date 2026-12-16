import { randomBytes } from "node:crypto";

import { admin } from "./support/helpers";

/**
 * Préparation commune, une fois avant tous les tests :
 *
 * 1. Purge des données des lancements précédents. La base locale n'est pas
 *    vidée entre deux lancements ; sans purge, les comptes de test
 *    s'accumulent et finissent par fausser les classements (limités aux 100
 *    premiers). Le CI repart d'une base neuve, la purge n'y coûte rien.
 *
 * 2. Attente des modèles de mail : juste après `supabase start`, le service
 *    d'auth répond déjà mais charge nos modèles quelques secondes plus tard ;
 *    entre-temps, il envoie son modèle par défaut (« Your sign-in link »),
 *    qui contient un lien et pas de code à 6 chiffres.
 */
export default async function globalSetup() {
  await purgeTestData();
  await waitForOtpTemplate();
}

/** Comptes de test : adresse en @test.local ; profils legacy de test : pseudo en leg-. */
async function purgeTestData() {
  const ids: string[] = [];
  for (let page = 1; ; page++) {
    const { data, error } = await admin.auth.admin.listUsers({ page, perPage: 1000 });
    if (error) throw error;
    ids.push(...data.users.filter((u) => u.email?.endsWith("@test.local")).map((u) => u.id));
    if (data.users.length < 1000) break;
  }
  // Profils legacy de test restés non réclamés (test interrompu).
  const { data: legacy, error: legacyError } = await admin
    .from("profiles")
    .select("id")
    .eq("is_legacy", true)
    .like("pseudo", "leg-%");
  if (legacyError) throw legacyError;
  ids.push(...(legacy ?? []).map((p) => p.id));
  if (ids.length === 0) return;

  // Ordre imposé par les clés étrangères : matchs (participants et événements
  // suivent en cascade), puis profils (classements et historiques suivent),
  // puis comptes d'auth.
  for (let i = 0; i < ids.length; i += 100) {
    const chunk = ids.slice(i, i + 100);
    await check(admin.from("matches").delete().in("created_by", chunk));
    await check(admin.from("match_participants").delete().in("profile_id", chunk));
    await check(admin.from("profiles").delete().in("id", chunk));
  }
  for (const id of ids) {
    const { error } = await admin.auth.admin.deleteUser(id);
    // Un profil legacy n'a pas de compte d'auth.
    if (error && error.status !== 404) throw error;
  }
  // Les matchs supprimés ont posé des points de reprise : on recalcule.
  await check(admin.rpc("recompute_ratings"));
}

async function check(query: PromiseLike<{ error: unknown }>) {
  const { error } = await query;
  if (error) throw error;
}

/**
 * Sonde : demande un code pour une adresse jetable et regarde le sujet du
 * mail reçu, avec des pauses croissantes.
 */
async function waitForOtpTemplate() {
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
  throw new Error(
    "L'auth locale n'envoie pas le modèle de mail avec le code OTP (supabase/templates/otp.html).",
  );
}
