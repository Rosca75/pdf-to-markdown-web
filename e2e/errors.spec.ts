import { expect, test } from "@playwright/test";
import { join } from "node:path";
import { CORPUS, open, row } from "./helpers";

test("a non-PDF fails with the engine message", async ({ page }) => {
  await open(page);
  await page.locator("#file-input").setInputFiles(join(CORPUS, "not_a_pdf.pdf"));
  const r = row(page, "not_a_pdf.pdf");
  await expect(r.locator(".chip")).toHaveText("Failed", { timeout: 30_000 });
  await expect(r.locator(".file-error")).not.toBeEmpty();
});

test("a file over the upload limit fails without being uploaded", async ({ page }) => {
  const converts: string[] = [];
  page.on("request", (req) => {
    if (req.url().includes("/api/convert")) converts.push(req.url());
  });
  await open(page);
  await page.locator("#file-input").setInputFiles({
    name: "huge.pdf",
    mimeType: "application/pdf",
    buffer: Buffer.alloc(2_500_000, 0x20),
  });
  const r = row(page, "huge.pdf");
  await expect(r.locator(".chip")).toHaveText("Failed");
  await expect(r.locator(".file-error")).toContainText("larger than the 1 MB upload limit");
  await page.waitForTimeout(500);
  expect(converts).toEqual([]);
});

// Sessions only exist with Easy Auth.
test("an expired session shows the sign-in notice @easyauth-only", async ({ page }) => {
  await page.route("**/api/convert", (route) =>
    route.fulfill({
      status: 401,
      contentType: "application/json",
      body: JSON.stringify({
        error: { code: "unauthenticated", message: "You are not signed in.", hint: "Reload the page to sign in." },
      }),
    }),
  );
  await open(page);
  await page.locator("#file-input").setInputFiles(join(CORPUS, "basic_structure.pdf"));
  await expect(page.locator("#notice-text")).toContainText("Your sign-in session has expired.");
  await expect(row(page, "basic_structure.pdf").locator(".chip")).toHaveText("Failed");
});

test("a busy server is retried until the file converts", async ({ page }) => {
  let busy = 1;
  await page.route("**/api/convert", async (route) => {
    if (busy > 0) {
      busy -= 1;
      await route.fulfill({
        status: 503,
        headers: { "Retry-After": "1" },
        contentType: "application/json",
        body: JSON.stringify({
          error: {
            code: "server_busy",
            message: "The server is busy converting other files.",
            hint: "The file will start automatically when a slot frees up.",
          },
        }),
      });
    } else {
      await route.continue();
    }
  });
  await open(page);
  await page.locator("#file-input").setInputFiles(join(CORPUS, "basic_structure.pdf"));
  await expect(row(page, "basic_structure.pdf").locator(".chip")).toHaveText("Ready", { timeout: 30_000 });
  expect(busy).toBe(0);
});
