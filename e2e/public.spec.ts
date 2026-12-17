import { expect, test } from "@playwright/test";

test.describe("visiteur non connecté", () => {
  test("consulte le classement", async ({ page }) => {
    await page.goto("/classement");
    await expect(page.getByRole("heading", { level: 1, name: "Classement FifaChamp" })).toBeVisible();
  });

  test("est renvoyé vers la connexion pour saisir un match", async ({ page }) => {
    await page.goto("/matchs/nouveau");
    await expect(page).toHaveURL(/\/login$/);
    await expect(page.locator("#email")).toBeVisible();
  });
});
