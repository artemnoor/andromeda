import { defineConfig } from "vitest/config";
import { fileURLToPath } from "node:url";

const sourceDirectory = fileURLToPath(new URL("./src", import.meta.url));
const appDirectory = fileURLToPath(new URL("./app", import.meta.url));
const db2Suites = ["tests/components/live-publication.test.tsx", "tests/db2/**/*.test.{ts,tsx}"];

export default defineConfig({
  css: {
    postcss: {
      plugins: [],
    },
  },
  resolve: {
    alias: {
      "@": sourceDirectory,
      "~": appDirectory,
    },
  },
  test: {
    environment: "jsdom",
    // Existing fixtures describe the original product contract. The DB2
    // fixtures require provenance headers even in a shell used for a legacy build.
    projects: [
      {
        extends: true,
        test: {
          name: "original",
          include: ["tests/**/*.test.{ts,tsx}"],
          exclude: db2Suites,
          env: { VITE_ANDROMEDA_DB2: "0" },
        },
      },
      {
        extends: true,
        test: { name: "db2", include: db2Suites, env: { VITE_ANDROMEDA_DB2: "1" } },
      },
    ],
    clearMocks: true,
    restoreMocks: true,
    coverage: {
      provider: "v8",
      reporter: ["text", "html", "lcov"],
      include: ["src/**/*.{ts,tsx}", "app/**/*.{ts,tsx}"],
      exclude: ["**/*.d.ts"],
    },
  },
});
