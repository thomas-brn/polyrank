import { expect, test } from "@playwright/test";

import { admin, createPlayer, login } from "./support/helpers";

async function globalRating(profileId: string) {
  const { data } = await admin
    .from("player_ratings")
    .select("rating, games!inner(slug)")
    .eq("profile_id", profileId)
    .eq("scope", "GLOBAL")
    .eq("games.slug", "fifachamp")
    .maybeSingle();
  return data ? Number(data.rating) : null;
}

test("un joueur saisit un match gagné : l'Elo et le classement suivent", async ({ page }) => {
  const winner = await createPlayer("gag");
  const loser = await createPlayer("per");

  await login(page, winner.email);

  // Saisie : l'adversaire est tagué via la recherche de pseudo.
  await page.goto("/matchs/nouveau");
  await page.getByPlaceholder("@nom").fill(loser.pseudo);
  await page.getByRole("button", { name: new RegExp(loser.pseudo) }).click();
  await expect(page.getByLabel("Joueur inscrit taggé")).toBeVisible();
  await page.locator('input[name="score_a"]').fill("3");
  await page.locator('input[name="score_b"]').fill("1");
  await page.getByRole("button", { name: "Enregistrer le match" }).click();

  // Le match apparaît dans l'historique.
  await expect(page).toHaveURL(/\/matchs$/);
  await expect(page.getByText(loser.pseudo).first()).toBeVisible();

  // L'Elo a été recalculé (match classé, validé dès sa création).
  expect(await globalRating(winner.id)).toBeGreaterThan(1000);
  expect(await globalRating(loser.id)).toBeLessThan(1000);

  // Le classement (mis en cache) reflète tout de suite le match : le
  // gagnant est au-dessus du perdant.
  await page.goto("/classement?all=1");
  const winnerLink = page.getByRole("link", { name: winner.pseudo });
  const loserLink = page.getByRole("link", { name: loser.pseudo });
  await expect(winnerLink).toBeVisible();
  await expect(loserLink).toBeVisible();
  const [winnerBox, loserBox] = await Promise.all([winnerLink.boundingBox(), loserLink.boundingBox()]);
  expect(winnerBox!.y).toBeLessThan(loserBox!.y);

  // Depuis le classement, on ouvre la fiche de l'adversaire.
  await loserLink.click();
  await expect(page).toHaveURL(new RegExp(`/joueurs/${loser.id}$`));
  await expect(page.getByRole("heading", { level: 1, name: loser.pseudo })).toBeVisible();
});
