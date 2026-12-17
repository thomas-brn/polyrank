import { expect, test } from "@playwright/test";

import { createPlayer, readOtp } from "./support/helpers";

test("un code OTP faux est refusé, le bon code connecte ensuite", async ({ page }) => {
  const player = await createPlayer("otp");

  await page.goto("/login");
  await page.locator("#email").fill(player.email);
  await page.getByRole("button", { name: "Recevoir le code" }).click();
  const code = await readOtp(player.email);

  // Un code différent du vrai (même longueur).
  const wrong = String((Number(code) + 1) % 1_000_000).padStart(6, "0");
  await page.locator("#code").fill(wrong);
  await page.getByRole("button", { name: "Se connecter" }).click();
  await expect(page.getByText("Code invalide ou expiré. Réessaie.")).toBeVisible();
  await expect(page).toHaveURL(/\/login$/);

  // Le vrai code reste utilisable après une erreur.
  await page.locator("#code").fill(code);
  await page.getByRole("button", { name: "Se connecter" }).click();
  await expect(page).toHaveURL(/\/profil$/);
});

test("à l'inscription, un pseudo déjà pris est signalé", async ({ page }) => {
  const existing = await createPlayer("pris");

  await page.goto("/inscription");
  await page.getByRole("button", { name: /Non, je crée un nouveau compte/ }).click();
  // La vérification ignore la casse : « PRIS-… » est le même pseudo.
  await page.locator("#pseudo").fill(existing.pseudo.toUpperCase());
  await expect(page.getByText("✗ Déjà pris")).toBeVisible();

  await page.locator("#pseudo").fill(`${existing.pseudo}x`);
  await expect(page.getByText("✓ Disponible")).toBeVisible();
});
