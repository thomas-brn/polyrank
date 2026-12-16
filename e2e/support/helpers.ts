import { randomBytes } from "node:crypto";

import { expect, type Page } from "@playwright/test";
import { createClient } from "@supabase/supabase-js";

/**
 * Outils partagés des tests E2E. Tout passe par le Supabase local
 * (voir playwright.config.ts, qui refuse une autre cible).
 */

/** Client `service_role` : contourne la RLS, réservé à la préparation des données. */
export const admin = createClient(
  process.env.E2E_SUPABASE_URL!,
  process.env.E2E_SUPABASE_SERVICE_ROLE_KEY!,
  { auth: { persistSession: false, autoRefreshToken: false } },
);

/**
 * Pseudo et email uniques : les tests tournent en parallèle et la base locale
 * n'est pas vidée entre deux lancements.
 */
export function uniquePlayer(prefix = "e2e") {
  const id = randomBytes(4).toString("hex"); // 8 caractères
  return { pseudo: `${prefix}-${id}`, email: `${prefix}-${id}@test.local` };
}

export type Player = { id: string; pseudo: string; email: string };

/** Crée un compte complet (auth + profil) sans passer par l'interface. */
export async function createPlayer(prefix?: string): Promise<Player> {
  const { pseudo, email } = uniquePlayer(prefix);
  const { data, error } = await admin.auth.admin.createUser({ email, email_confirm: true });
  if (error || !data.user) throw error ?? new Error("Utilisateur non créé");

  // Le profil vide est créé par le trigger handle_new_user : on le complète.
  const { data: school } = await admin.from("schools").select("id").eq("slug", "angers").single();
  const { error: profileError } = await admin
    .from("profiles")
    .update({ pseudo, school_id: school!.id, annee: "4A" })
    .eq("id", data.user.id);
  if (profileError) throw profileError;

  return { id: data.user.id, pseudo, email };
}

/**
 * Crée un profil « legacy » (importé du Google Sheet Champish) : sans compte
 * d'auth, réclamable à l'inscription. Le préfixe `leg-` permet la purge.
 */
export async function createLegacyPlayer(): Promise<Omit<Player, "email">> {
  const { pseudo } = uniquePlayer("leg");
  const { data: school } = await admin.from("schools").select("id").eq("slug", "angers").single();
  const { data, error } = await admin
    .from("profiles")
    .insert({ pseudo, school_id: school!.id, is_legacy: true })
    .select("id")
    .single();
  if (error) throw error;
  return { id: data.id, pseudo };
}

/** Enregistre un match FifaChamp classé 1V1, gagné par `winner`, puis recalcule l'Elo. */
export async function recordMatch(winner: string, loser: string, createdBy = winner) {
  const { data: game } = await admin.from("games").select("id").eq("slug", "fifachamp").single();
  const { data: match, error } = await admin
    .from("matches")
    .insert({ game_id: game!.id, created_by: createdBy, format: "1V1", played_at: new Date().toISOString(), winner_side: "A", score_a: 2, score_b: 0 })
    .select("id")
    .single();
  if (error) throw error;
  const { error: pError } = await admin.from("match_participants").insert([
    { match_id: match.id, side: "A", profile_id: winner, is_creator: createdBy === winner },
    { match_id: match.id, side: "B", profile_id: loser, is_creator: createdBy === loser },
  ]);
  if (pError) throw pError;
  const { error: rError } = await admin.rpc("recompute_ratings");
  if (rError) throw rError;
  return match.id as string;
}

/** Note Elo d'un joueur (null s'il n'a joué aucun match classé dans ce jeu). */
export async function rating(profileId: string, game: "fifachamp" | "coincoin" = "fifachamp") {
  const { data } = await admin
    .from("player_ratings")
    .select("rating, games!inner(slug)")
    .eq("profile_id", profileId)
    .eq("scope", "GLOBAL")
    .eq("games.slug", game)
    .maybeSingle();
  return data ? Number(data.rating) : null;
}

/**
 * Lit le code OTP du dernier mail reçu par `email` dans Mailpit (le serveur
 * mail de la stack locale). Réessaie le temps que le mail arrive.
 */
export async function readOtp(email: string): Promise<string> {
  const mailpit = process.env.E2E_MAILPIT_URL!;
  let code: string | undefined;
  await expect
    .poll(
      async () => {
        const search = await fetch(
          `${mailpit}/api/v1/search?query=${encodeURIComponent(`to:"${email}"`)}`,
        ).then((r) => r.json());
        const latest = search.messages?.[0];
        if (!latest) return undefined;
        const message = await fetch(`${mailpit}/api/v1/message/${latest.ID}`).then((r) => r.json());
        code = /\b(\d{6})\b/.exec(message.Text ?? "")?.[1];
        return code;
      },
      { message: `code OTP pour ${email}`, timeout: 10_000 },
    )
    .toMatch(/^\d{6}$/);
  return code!;
}

/** Connexion par l'interface, comme un vrai utilisateur : email, puis code reçu. */
export async function login(page: Page, email: string) {
  await page.goto("/login");
  await page.locator("#email").fill(email);
  await page.getByRole("button", { name: "Recevoir le code" }).click();
  await page.locator("#code").fill(await readOtp(email));
  await page.getByRole("button", { name: "Se connecter" }).click();
  await expect(page).toHaveURL(/\/profil$/);
}
