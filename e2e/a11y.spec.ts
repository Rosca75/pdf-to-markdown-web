import { expect, test } from "@playwright/test";
import { join } from "node:path";
import { CORPUS, open, row } from "./helpers";

// Keyboard checks run once, in the `none` project.
test("the drop zone is reachable by keyboard and opens the file chooser @none-only", async ({ page }) => {
  await open(page);
  let reached = false;
  for (let i = 0; i < 15 && !reached; i++) {
    await page.keyboard.press("Tab");
    reached = await page.evaluate(() => document.activeElement?.id === "dropzone");
  }
  expect(reached).toBe(true);
  const [chooser] = await Promise.all([page.waitForEvent("filechooser"), page.keyboard.press("Enter")]);
  expect(chooser.isMultiple()).toBe(true);
});

test("file row buttons are reachable by keyboard @none-only", async ({ page }) => {
  await open(page);
  await page.locator("#file-input").setInputFiles(join(CORPUS, "basic_structure.pdf"));
  const r = row(page, "basic_structure.pdf");
  await expect(r.locator(".chip")).toHaveText("Ready", { timeout: 30_000 });
  await page.locator("#dropzone").focus();
  const seen = new Set<string>();
  for (let i = 0; i < 10; i++) {
    await page.keyboard.press("Tab");
    const label = await page.evaluate(
      () => (document.activeElement as HTMLElement | null)?.getAttribute("aria-label") ??
        (document.activeElement as HTMLElement | null)?.className ?? "",
    );
    seen.add(label);
  }
  expect([...seen]).toContain("file-main");
  expect([...seen]).toContain("Remove basic_structure.pdf");
});
