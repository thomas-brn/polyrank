import { expect, test } from "@playwright/test";

import { readOtp, uniquePlayer } from "./support/helpers";

test("un nouvel élève crée son compte avec un code reçu par email", async ({ page }) => {
  const { pseudo, email } = uniquePlayer("ins");

  await page.goto("/inscription");
  await page.getByRole("button", { name: /Non, je crée un nouveau compte/ }).click();

  // Étape 1 : profil public.
  await page.locator("#pseudo").fill(pseudo);
  await page.locator("#ecole").selectOption({ label: "Angers" });
  await page.locator("#annee").selectOption("4A");
  await page.getByRole("button", { name: "Continuer" }).click();

  // Étape 2 : email, puis code à 6 chiffres lu dans le serveur mail local.
  await page.locator("#email").fill(email);
  await page.getByRole("button", { name: "Recevoir le code" }).click();
  await page.locator("#code").fill(await readOtp(email));
  await page.getByRole("button", { name: "Valider et créer mon compte" }).click();

  // Le compte est créé et complété : on arrive sur son profil.
  await expect(page).toHaveURL(/\/profil$/);
  await expect(page.getByRole("heading", { level: 1, name: pseudo })).toBeVisible();
});
