import { expect, test, type Page } from "@playwright/test";

import { createPlayer, login, rating } from "./support/helpers";

/** Tague l'adversaire dans le formulaire de saisie, via la recherche de pseudo. */
async function tagOpponent(page: Page, pseudo: string) {
  await page.getByPlaceholder("@nom").fill(pseudo);
  await page.getByRole("button", { name: new RegExp(pseudo) }).click();
  await expect(page.getByLabel("Joueur inscrit taggé")).toBeVisible();
}

test("CoinCoin : un match sans score se saisit au vainqueur et ne touche que l'Elo CoinCoin", async ({
  page,
  context,
  baseURL,
}) => {
  const winner = await createPlayer("coin");
  const loser = await createPlayer("coin");

  await login(page, winner.email);
  // Le sport actif est porté par un cookie (sélecteur de sport de l'en-tête).
  await context.addCookies([{ name: "polyrank-mode", value: "coincoin", url: baseURL! }]);

  await page.goto("/matchs/nouveau");
  await expect(page.getByRole("heading", { level: 1, name: "Nouveau match de CoinCoin" })).toBeVisible();
  // Pas de score chiffré au CoinCoin : on désigne le camp gagnant.
  await expect(page.locator('input[name="score_a"]')).toHaveCount(0);
  await tagOpponent(page, loser.pseudo);
  await page.getByText("Mon camp gagne").click();
  await page.getByRole("button", { name: "Enregistrer le match" }).click();
  await expect(page).toHaveURL(/\/matchs$/);

  expect(await rating(winner.id, "coincoin")).toBeGreaterThan(1000);
  expect(await rating(loser.id, "coincoin")).toBeLessThan(1000);
  // Les classements sont séparés par jeu.
  expect(await rating(winner.id, "fifachamp")).toBeNull();
});

test("un match amical apparaît dans l'historique sans toucher à l'Elo", async ({ page }) => {
  const me = await createPlayer("ami");
  const friend = await createPlayer("ami");

  await login(page, me.email);
  await page.goto("/matchs/nouveau");
  await tagOpponent(page, friend.pseudo);
  await page.locator('input[name="score_a"]').fill("4");
  await page.getByRole("button", { name: "Match amical" }).click();
  await expect(page.getByText("Ce match n'influera pas le classement")).toBeVisible();
  await page.getByRole("button", { name: "Enregistrer le match" }).click();

  await expect(page).toHaveURL(/\/matchs$/);
  await expect(page.getByText(friend.pseudo).first()).toBeVisible();
  expect(await rating(me.id)).toBeNull();
  expect(await rating(friend.id)).toBeNull();
});
