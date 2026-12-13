import { expect, test } from "@playwright/test";
import { isEasyAuth, open } from "./helpers";

test("the page loads with the new tagline and the user badge", async ({ page }, info) => {
  const errors: string[] = [];
  page.on("console", (m) => {
    if (m.type() === "error") errors.push(m.text());
  });
  page.on("pageerror", (e) => errors.push(e.message));

  await open(page);
  await expect(page.locator("h1")).toHaveText("PDF2MD");
  await expect(page.locator(".tagline")).toHaveText(
    "PDF in, Markdown out. Files are converted in memory and never stored.",
  );
  const signOut = page.locator("#sign-out");
  if (isEasyAuth(info)) {
    await expect(page.locator("#user-name")).toHaveText("Test User");
    await expect(signOut).toBeVisible();
    await expect(signOut).toHaveAttribute("href", "/.auth/logout");
    await expect(signOut).toHaveText("Sign out");
  } else {
    await expect(page.locator("#user-name")).toHaveText("Anonymous");
    await expect(signOut).toBeHidden();
  }
  await expect(page.locator("#dropzone")).toBeVisible();
  await page.screenshot({ path: info.outputPath(`app-${info.project.name}.png`) });
  expect(errors).toEqual([]);
});
