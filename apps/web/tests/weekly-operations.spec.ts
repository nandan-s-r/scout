import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect, test } from "@playwright/test";

test("an analyst downloads a weekly Operations CSV, including a quiet India week", async ({ page, request, baseURL }) => {
  const local = (url: string) => ["127.0.0.1", "localhost", "[::1]"].includes(new URL(url).hostname);
  if (!baseURL || !local(baseURL)) throw new Error("Use a local fixture workspace.");
  const root = fileURLToPath(new URL("../../..", import.meta.url));
  const config = JSON.parse(execFileSync("supabase", ["status", "-o", "json"], {
    cwd: root, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"],
  }));
  if (!local(config.API_URL)) throw new Error("Use a disposable loopback backend.");
  const filename = process.env.SCOUT_LOCAL_LOGIN || root + "/.scout-local/demo/login.json";
  const { workspace_id } = JSON.parse(readFileSync(filename, "utf8"));
  const email = `weekly-${randomUUID()}@scout.invalid`;
  const password = randomUUID();
  const headers = { apikey: config.SECRET_KEY };
  const created = await request.post(config.API_URL + "/auth/v1/admin/users", {
    headers, data: { email, password, email_confirm: true },
  });
  expect(created.status()).toBe(200);
  const member = await request.post(config.API_URL + "/rest/v1/workspace_members", {
    headers, data: { workspace_id, user_id: (await created.json()).id, role: "analyst" },
  });
  expect(member.status()).toBe(201);
  await page.goto("/");
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Sign in" }).click();
  await page.getByRole("link", { name: "Operations", exact: true }).click();
  const button = page.getByRole("button", { name: "Download weekly CSV" });
  async function download() {
    const pending = page.waitForEvent("download");
    await button.click();
    const file = await pending;
    return { filename: file.suggestedFilename(), csv: readFileSync((await file.path())!, "utf8") };
  }
  const current = await download();
  expect(current.csv).toMatch(/"selected_week","screening","active_companies","","","[1-9][0-9]*"/);
  expect(current.csv).toMatch(/"reserved_in_week_current_settlement","usage","charged_units","http","page_fetch","[1-9][0-9]*"/);
  expect(current.csv).toContain('"at_export","workspace","contains_authored_fixtures","","","true"');
  await page.getByLabel("Week containing").fill("2001-01-07");
  const quiet = await download();
  expect(quiet.filename).toBe("scout-weekly-2001-01-01.csv");
  expect(quiet.csv).toContain('"2001-01-01","2001-01-07","Asia/Kolkata"');
  expect(quiet.csv).toContain('"reserved_in_week","usage","resource_attempts","","","0"');
  expect(quiet.csv).toContain('"current_for_weekly_cohort","screening","qualified","","","0"');
  expect(quiet.csv).toContain('"current_for_weekly_cohort","screening","evidence_coverage_percent","","",""');
  expect(quiet.csv).toContain('"at_export","queue","oldest_queued_job_created_at"');
  expect(quiet.csv).toContain('"at_export","workers","recent"');
  expect(quiet.csv).toContain('\r\n');
  expect(quiet.csv).not.toContain(email);
});
