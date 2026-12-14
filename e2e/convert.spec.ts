import { expect, test } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { CORPUS, expectReady, open, row } from "./helpers";

test("one PDF converts, previews, copies and downloads", async ({ page, context, browserName }) => {
  await open(page);
  await page.locator("#file-input").setInputFiles(join(CORPUS, "basic_structure.pdf"));
  await expectReady(page, "basic_structure.pdf");
  await expect(row(page, "basic_structure.pdf").locator(".file-main")).toHaveAttribute(
    "title",
    /^basic_structure\.pdf · \d+(\.\d)? (B|KB)$/,
  );

  await row(page, "basic_structure.pdf").locator(".file-main").click();
  await expect(page.locator("#pv-rendered h1")).toHaveText("Annual Report");

  await page.locator("#pv-mode").click();
  await expect(page.locator("#pv-text")).toContainText("# Annual Report");

  if (browserName === "chromium") {
    await context.grantPermissions(["clipboard-read", "clipboard-write"]);
    await page.locator("#copy").click();
    await expect(page.locator("#copy")).toHaveText("Copied");
    const clip = await page.evaluate(() => navigator.clipboard.readText());
    expect(clip).toContain("# Annual Report");
  }

  const [download] = await Promise.all([
    page.waitForEvent("download"),
    page.locator("#convert").click(),
  ]);
  expect(download.suggestedFilename()).toBe("basic_structure.md");
  const text = await readFile(await download.path(), "utf8");
  expect(text).toContain("## Market overview");
  await expect(page.locator("#result-summary")).toContainText("basic_structure.md downloaded");
});
