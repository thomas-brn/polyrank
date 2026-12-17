import { expect, test } from "@playwright/test";

import {
  admin,
  createLegacyPlayer,
  createPlayer,
  rating,
  readOtp,
  recordMatch,
  uniquePlayer,
} from "./support/helpers";

test("un ancien joueur du Google Sheet récupère son historique", async ({ page }) => {
  // Un profil legacy (sans compte) qui a gagné un match importé.
  const legacy = await createLegacyPlayer();
  const opponent = await createPlayer("adv");
  const matchId = await recordMatch(legacy.id, opponent.id, opponent.id);
  const legacyRating = await rating(legacy.id);
  expect(legacyRating).toBeGreaterThan(1000);

  // Réclamation : choisir son ancien pseudo, compléter l'année, vérifier l'email.
  const { email } = uniquePlayer("leg");
  await page.goto("/inscription");
  await page.getByRole("button", { name: /Oui, je récupère mon historique/ }).click();
  await page.getByPlaceholder("Rechercher un pseudo...").fill(legacy.pseudo);
  await page.getByRole("button", { name: new RegExp(legacy.pseudo) }).click();
  await page.locator("#annee").selectOption("5A");
  await page.getByRole("button", { name: "Continuer" }).click();
  await page.locator("#claim-email").fill(email);
  await page.getByRole("button", { name: "Recevoir le code" }).click();
  await page.locator("#code").fill(await readOtp(email));
  await page.getByRole("button", { name: "Récupérer mon historique" }).click();

  // Le compte porte l'ancien pseudo.
  await expect(page).toHaveURL(/\/profil$/);
  await expect(page.getByRole("heading", { level: 1, name: legacy.pseudo })).toBeVisible();

  // En base : le profil legacy est fusionné dans le nouveau compte, avec son
  // match et son Elo, puis supprimé.
  const { data: users } = await admin.auth.admin.listUsers({ perPage: 1000 });
  const user = users.users.find((u) => u.email === email)!;
  const { data: profile } = await admin
    .from("profiles")
    .select("pseudo, annee, is_legacy")
    .eq("id", user.id)
    .single();
  expect(profile).toEqual({ pseudo: legacy.pseudo, annee: "5A", is_legacy: false });
  const { count } = await admin.from("profiles").select("id", { count: "exact", head: true }).eq("id", legacy.id);
  expect(count).toBe(0);
  const { data: participant } = await admin
    .from("match_participants")
    .select("profile_id")
    .eq("match_id", matchId)
    .eq("side", "A")
    .single();
  expect(participant!.profile_id).toBe(user.id);
  expect(await rating(user.id)).toBe(legacyRating);
});
