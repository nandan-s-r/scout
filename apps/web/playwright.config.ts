import { fileURLToPath } from "node:url";
import { defineConfig } from "@playwright/test";

process.env.SCOUT_LOCAL_LOGIN ||= fileURLToPath(new URL("../../.scout-local/demo/login.json", import.meta.url));
export default defineConfig({
  testDir: "./tests",
  workers: 1,
  timeout: 45000,
  use: {
    baseURL: process.env.SCOUT_WEB_URL || "http://127.0.0.1:5173",
    launchOptions: process.env.SCOUT_CHROMIUM_PATH
      ? { executablePath: process.env.SCOUT_CHROMIUM_PATH }
      : {},
  },
});
