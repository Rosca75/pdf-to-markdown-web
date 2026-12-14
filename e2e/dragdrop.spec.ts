import { expect, test } from "@playwright/test";
import { corpus, open, row } from "./helpers";

test("HTML5 drag and drop adds PDFs and skips other files", async ({ page }) => {
  await open(page);
  const pdf = corpus("basic_structure.pdf").toString("base64");

  await page.evaluate(() => {
    const dt = new DataTransfer();
    dt.items.add(new File(["x"], "probe.pdf", { type: "application/pdf" }));
    window.dispatchEvent(new DragEvent("dragenter", { dataTransfer: dt, bubbles: true }));
  });
  await expect(page.locator("#dropzone")).toHaveClass(/is-dragging/);

  await page.evaluate((b64) => {
    const bytes = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
    const dt = new DataTransfer();
    dt.items.add(new File([bytes], "dropped.pdf", { type: "application/pdf" }));
    window.dispatchEvent(new DragEvent("drop", { dataTransfer: dt, bubbles: true, cancelable: true }));
  }, pdf);
  await expect(page.locator("#dropzone")).not.toHaveClass(/is-dragging/);
  await expect(row(page, "dropped.pdf")).toHaveCount(1);
  await expect(row(page, "dropped.pdf").locator(".chip")).toHaveText("Ready", { timeout: 30_000 });

  await page.evaluate(() => {
    const dt = new DataTransfer();
    dt.items.add(new File(["hello"], "notes.txt", { type: "text/plain" }));
    window.dispatchEvent(new DragEvent("dragenter", { dataTransfer: dt, bubbles: true }));
    window.dispatchEvent(new DragEvent("drop", { dataTransfer: dt, bubbles: true, cancelable: true }));
  });
  await expect(page.locator("#notice-text")).toContainText(
    "This file is not a PDF and was skipped: notes.txt",
  );
  await expect(page.locator("#files li.file")).toHaveCount(1);
});
