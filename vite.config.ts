import { defineConfig } from "vitest/config";

// The dev server proxies the API to a locally running pdf2md-web backend.
export default defineConfig({
  clearScreen: false,
  server: {
    port: 5173,
    strictPort: true,
    host: "127.0.0.1",
    proxy: {
      "/api": "http://127.0.0.1:8000",
      "/healthz": "http://127.0.0.1:8000",
    },
  },
  build: {
    outDir: "dist",
    target: "es2022",
    sourcemap: false,
  },
  test: {
    environment: "jsdom",
    pool: "threads",
    include: ["src/**/*.test.ts"],
    exclude: ["e2e/**"],
  },
});
