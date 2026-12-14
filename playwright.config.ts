import { defineConfig } from "@playwright/test";

// Test principal injected the way App Service Easy Auth does (fake values).
const principal = Buffer.from(
  JSON.stringify({
    auth_typ: "aad",
    claims: [{ typ: "name", val: "Test User" }],
    name_typ: "name",
    role_typ: "roles",
  }),
).toString("base64");

export default defineConfig({
  testDir: "e2e",
  fullyParallel: false,
  workers: 1,
  reporter: process.env.CI ? [["list"], ["github"]] : "list",
  use: {
    trace: "off",
    viewport: { width: 1100, height: 720 },
    acceptDownloads: true,
    launchOptions: { executablePath: process.env.PW_CHROMIUM_PATH || undefined },
  },
  projects: [
    { name: "none", grepInvert: /@easyauth-only/, use: { baseURL: "http://127.0.0.1:18081" } },
    {
      name: "easyauth",
      grepInvert: /@none-only/,
      use: {
        baseURL: "http://127.0.0.1:18082",
        extraHTTPHeaders: {
          "X-MS-CLIENT-PRINCIPAL-ID": "11111111-1111-1111-1111-111111111111",
          "X-MS-CLIENT-PRINCIPAL-NAME": "test.user@example.com",
          "X-MS-CLIENT-PRINCIPAL": principal,
        },
      },
    },
  ],
  webServer: [
    {
      command: "bash scripts/e2e-server.sh 18081 none",
      url: "http://127.0.0.1:18081/healthz",
      reuseExistingServer: false,
      timeout: 60_000,
    },
    {
      command: "bash scripts/e2e-server.sh 18082 easyauth",
      url: "http://127.0.0.1:18082/healthz",
      reuseExistingServer: false,
      timeout: 60_000,
    },
  ],
});
