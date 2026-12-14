import { expect, test } from "@playwright/test";
import { join } from "node:path";
import { CORPUS, open, row } from "./helpers";

test("a password-protected PDF unlocks with the right password", async ({ page }) => {
  await open(page);
  await page.locator("#file-input").setInputFiles(join(CORPUS, "encrypted_user_password.pdf"));
  const r = row(page, "encrypted_user_password.pdf");
  await expect(r.locator(".chip")).toHaveText("Password required", { timeout: 30_000 });
  const pw = r.locator("input.pw-input");
  await expect(pw).toBeVisible();

  await pw.fill("wrong");
  await r.getByRole("button", { name: "Unlock" }).click();
  await expect(r.locator(".file-note")).toContainText("That password is incorrect", { timeout: 30_000 });

  await r.locator("input.pw-input").fill("secret");
  await r.getByRole("button", { name: "Unlock" }).click();
  await expect(r.locator(".chip")).toHaveText("Ready", { timeout: 30_000 });
  await r.locator(".file-main").click();
  await expect(page.locator("#pv-rendered")).toContainText("Protected Document");
});
