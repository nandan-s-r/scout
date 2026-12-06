import { execFileSync, spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { expect, test } from "@playwright/test";

test("authored fixture notice follows the workspace on desktop and mobile", async ({ page, request, baseURL }) => {
  const local = (url: string) => ["localhost", "127.0.0.1", "[::1]"].includes(new URL(url).hostname);
  const root = fileURLToPath(new URL("../../..", import.meta.url));
  if (!baseURL || !local(baseURL)) throw new Error("Use the local fixture workspace.");
  const config = JSON.parse(execFileSync("supabase", ["status", "-o", "json"], {
    cwd: root, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"],
  }));
  if (!local(config.API_URL)) throw new Error("Use a disposable loopback Supabase project.");
  const filename = process.env.SCOUT_LOCAL_LOGIN || root + "/.scout-local/demo/login.json";
  const fixtureWorkspace = JSON.parse(readFileSync(filename, "utf8")).workspace_id;
  const state = mkdtempSync(join(tmpdir(), "scout-unmarked-"));
  let normalLogin: { email: string; password: string; workspace_id: string };
  try {
    execFileSync("python3", ["scripts/local.py", "init", "--state", state], { cwd: root });
    normalLogin = JSON.parse(readFileSync(join(state, "login.json"), "utf8"));
    const refused = spawnSync("python3", ["tests/integration/local_stack.py", state], { cwd: root, encoding: "utf8" });
    expect(refused.status).toBe(1);
    expect(refused.stderr).toContain("Choose a new local state directory to seed authored fixtures");
  } finally {
    rmSync(state, { recursive: true, force: true });
  }
  const { email, password, workspace_id: normal } = normalLogin;
  const login = await request.post(config.API_URL + "/auth/v1/token?grant_type=password", {
    headers: { apikey: config.PUBLISHABLE_KEY }, data: { email, password },
  });
  expect(login.status()).toBe(200);
  const session = await login.json();
  const unshared = await request.get(config.API_URL + "/rest/v1/workspaces?id=eq." + fixtureWorkspace +
    "&select=contains_authored_fixtures", {
    headers: { apikey: config.PUBLISHABLE_KEY, authorization: "Bearer " + session.access_token },
  });
  expect(unshared.status()).toBe(200);
  expect(await unshared.json()).toEqual([]);
  const headers = { apikey: config.SECRET_KEY };
  // An unmarked workspace can have any display name, including the fixture's name.
  const renamed = await request.patch(config.API_URL + "/rest/v1/workspaces?id=eq." + normal, {
    headers, data: { name: "Scout demo" },
  });
  expect(renamed.status()).toBe(204);
  const member = await request.post(config.API_URL + "/rest/v1/workspace_members", {
    headers, data: { workspace_id: fixtureWorkspace, user_id: session.user.id, role: "viewer" },
  });
  expect(member.status()).toBe(201);

  await page.goto("/");
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Sign in" }).click();
  const picker = page.getByRole("combobox", { name: "Workspace", exact: true });
  const notice = page.getByRole("note", { name: "Demo workspace" });
  await picker.selectOption(fixtureWorkspace);
  await expect(notice).toContainText("Contains authored fixture data");
  await page.getByRole("link", { name: "Companies", exact: true }).click();
  await page.getByRole("link", { name: "Example Optics", exact: true }).first().click();
  await expect(page.getByRole("heading", { name: "Example Optics" })).toBeVisible();
  await page.setViewportSize({ width: 360, height: 740 });
  await page.keyboard.press("End");
  await expect(notice).toBeInViewport({ ratio: 1 });
  await page.getByRole("button", { name: "Open navigation" }).click();
  const menu = page.getByRole("dialog", { name: "Workspace navigation" });
  await expect(menu.getByRole("note", { name: "Demo workspace" })).toBeInViewport({ ratio: 1 });
  await menu.getByRole("link", { name: "Research queue" }).click();
  await expect(notice).toBeInViewport({ ratio: 1 });
  await picker.selectOption(normal);
  await expect(page.getByRole("heading", { name: "Scouting desk" })).toBeVisible();
  await expect(notice).toHaveCount(0);
  await page.getByRole("button", { name: "Open navigation" }).click();
  await expect(menu.getByRole("note")).toHaveCount(0);
  await page.keyboard.press("Escape");
  await picker.selectOption(fixtureWorkspace);
  await expect(notice).toBeInViewport({ ratio: 1 });
});
