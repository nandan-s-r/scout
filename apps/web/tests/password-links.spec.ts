import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { fileURLToPath } from "node:url";
import { expect, test } from "@playwright/test";

const root = fileURLToPath(new URL("../../..", import.meta.url));
const loopback = (url: string) => ["127.0.0.1", "localhost", "[::1]"].includes(new URL(url).hostname);

test("invite and recovery sessions set a password before workspace admission", async ({ page, request, baseURL, browser }, testInfo) => {
  if (!baseURL || !loopback(baseURL)) throw new Error("Use an isolated local Scout client.");
  const status = JSON.parse(execFileSync("supabase", ["status", "-o", "json"], {
    cwd: root, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"],
  }));
  if (!loopback(status.API_URL)) throw new Error("Use a local Supabase stack.");
  const email = `invite-${randomUUID()}@scout.invalid`;
  const password = randomUUID();
  const replacement = randomUUID();

  let invitedId: string;

  async function openLink(type: "invite" | "recovery") {
    // generate_link returns a link for testing without sending a message.
    const generated = await request.post(status.API_URL + "/auth/v1/admin/generate_link", {
      headers: { apikey: status.SECRET_KEY }, data: { email, type },
    });
    expect(generated.status()).toBe(200);
    const profile = await generated.json();
    invitedId = profile.id;
    const action = profile.action_link;
    if (!loopback(action)) throw new Error("Expected a local Auth verification URL.");
    const verified = await request.get(action, { maxRedirects: 0 });
    expect([302, 303]).toContain(verified.status());
    const fragment = new URL(verified.headers().location).hash;
    if (!fragment) throw new Error("Auth did not issue a callback fragment.");
    // Local smoke servers can have an ephemeral port. Replay the verified callback
    // at that local site while keeping credentials out of test-step URLs.
    await page.route("**/__scout_local_auth_callback", route =>
      route.fulfill({ status: 302, headers: { location: "/" + fragment } }), { times: 1 });
    await page.goto("/__scout_local_auth_callback");
    await expect(page.getByRole("heading", { name: "Set your password" })).toBeVisible();
  }

  async function setPassword(value: string) {
    await page.getByLabel("New password").fill(value);
    await page.getByLabel("Confirm password").fill(value);
    await page.getByRole("button", { name: "Save password" }).click();
    await expect(page.getByRole("heading", { name: "Workspace access required" })).toBeVisible();
    await page.getByRole("button", { name: "Sign out" }).click();
  }

  await openLink("invite");
  await page.reload();
  await setPassword(password);
  await openLink("recovery");
  await setPassword(replacement);
  const login = (value: string) => request.post(status.API_URL + "/auth/v1/token?grant_type=password", {
    headers: { apikey: status.PUBLISHABLE_KEY }, data: { email, password: value },
  });
  expect((await login(password)).status()).toBe(400);
  expect((await login(replacement)).status()).toBe(200);
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(replacement);
  await page.getByRole("button", { name: "Sign in" }).click();
  await expect(page.getByRole("heading", { name: "Workspace access required" })).toBeVisible();

  const adminEmail = `first-admin-${randomUUID()}@scout.invalid`;
  const adminPassword = randomUUID();
  const created = await request.post(status.API_URL + "/auth/v1/admin/users", {
    headers: { apikey: status.SECRET_KEY },
    data: { email: adminEmail, password: adminPassword, email_confirm: true },
  });
  expect(created.status()).toBe(200);
  const adminId = (await created.json()).id;
  const dbContainer = execFileSync("python3", ["-c",
    'import tomllib; print("supabase_db_" + tomllib.load(open("supabase/config.toml","rb"))["project_id"])',
  ], { cwd: root, encoding: "utf8" }).trim();
  execFileSync("docker", ["exec", "-i", dbContainer, "psql", "-Xq", "-U", "postgres",
    "-v", `workspace_id=${randomUUID()}`, "-v", `admin_id=${adminId}`, "-v", "workspace_name=Pilot browser"],
  { input: readFileSync(root + "/scripts/provision-admin.sql") });
  const manager = await browser.newContext({ baseURL, ignoreHTTPSErrors: testInfo.project.use.ignoreHTTPSErrors });
  try {
    const adminPage = await manager.newPage();
    await adminPage.goto("/");
    await adminPage.getByLabel("Work email").fill(adminEmail);
    await adminPage.getByLabel("Password", { exact: true }).fill(adminPassword);
    await adminPage.getByRole("button", { name: "Sign in" }).click();
    await adminPage.getByRole("link", { name: "Operations", exact: true }).click();
    await adminPage.getByLabel("Provisioned user ID").fill(invitedId!);
    await adminPage.locator("select[name=role]").selectOption("analyst");
    await adminPage.getByRole("button", { name: "Save membership" }).click();
    await expect(adminPage.getByText("Membership updated.")).toBeVisible();
    await page.getByRole("button", { name: "Check membership" }).click();
    await expect(page.getByRole("heading", { name: "Scouting desk" })).toBeVisible();
    await adminPage.locator("select[name=status]").selectOption("revoked");
    await adminPage.getByRole("button", { name: "Save membership" }).click();
    await expect(adminPage.getByRole("row").filter({ hasText: invitedId! })).toContainText("revoked");
    await page.reload();
    await expect(page.getByRole("heading", { name: "Workspace access required" })).toBeVisible();
  } finally {
    await manager.close();
  }
});
