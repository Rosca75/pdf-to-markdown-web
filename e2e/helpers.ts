import { expect, type Page, type TestInfo } from "@playwright/test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

export const CORPUS = join(process.cwd(), "tests", "corpus");

export function corpus(name: string): Buffer {
  return readFileSync(join(CORPUS, name));
}

export const isEasyAuth = (info: TestInfo) => info.project.name === "easyauth";

/** Open the app and wait for the badge, i.e. for `/api/me` to have answered. */
export async function open(page: Page): Promise<void> {
  await page.goto("/");
  await expect(page.locator("#user")).toBeVisible();
}

export function row(page: Page, name: string) {
  return page.locator("#files li.file").filter({ has: page.locator(".file-name", { hasText: name }) });
}

export async function addFiles(
  page: Page,
  files: { name: string; buffer: Buffer; mimeType?: string; lastModified?: number }[],
): Promise<void> {
  await page.locator("#file-input").setInputFiles(
    files.map((f) => ({ name: f.name, mimeType: f.mimeType ?? "application/pdf", buffer: f.buffer })),
  );
}

export async function expectReady(page: Page, name: string): Promise<void> {
  await expect(row(page, name).locator(".chip")).toHaveText("Ready", { timeout: 30_000 });
}
