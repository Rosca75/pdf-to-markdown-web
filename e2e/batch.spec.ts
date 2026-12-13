import { expect, test } from "@playwright/test";
import { unzipSync } from "fflate";
import { readFile } from "node:fs/promises";
import { corpus, expectReady, open } from "./helpers";

test("several files download as one ZIP with collision-safe names", async ({ page }) => {
  await open(page);
  await page.locator("#file-input").setInputFiles([
    { name: "basic_structure.pdf", mimeType: "application/pdf", buffer: corpus("basic_structure.pdf") },
    { name: "title_page.pdf", mimeType: "application/pdf", buffer: corpus("title_page.pdf") },
  ]);
  // Same name, different content and lastModified: a distinct file.
  const lists = corpus("lists.pdf").toString("base64");
  await page.evaluate((b64) => {
    const bytes = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
    const file = new File([bytes], "basic_structure.pdf", {
      type: "application/pdf",
      lastModified: Date.now() - 86_400_000,
    });
    const input = document.querySelector<HTMLInputElement>("#file-input")!;
    const dt = new DataTransfer();
    dt.items.add(file);
    input.files = dt.files;
    input.dispatchEvent(new Event("change", { bubbles: true }));
  }, lists);

  await expect(page.locator("#files li.file")).toHaveCount(3);
  await expect(page.locator("#files li.file .chip")).toHaveText(["Ready", "Ready", "Ready"], {
    timeout: 30_000,
  });
  await expectReady(page, "title_page.pdf");

  const [download] = await Promise.all([
    page.waitForEvent("download"),
    page.locator("#convert").click(),
  ]);
  expect(download.suggestedFilename()).toMatch(/^pdf2md-\d{8}-\d{6}\.zip$/);
  const zip = unzipSync(new Uint8Array(await readFile(await download.path())));
  expect(Object.keys(zip).sort()).toEqual(
    ["basic_structure (1).md", "basic_structure.md", "title_page.md"].sort(),
  );
  await expect(page.locator("#result-summary")).toContainText(
    `3 files downloaded as ${download.suggestedFilename()}`,
  );
});
