import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect, test, type Locator, type Page } from "@playwright/test";

async function signIn(page: Page, url: string, email: string, password: string) {
  await page.goto(url);
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Sign in" }).click();
  await expect(page.getByRole("heading", { name: "Scouting desk" })).toBeVisible();
}

async function openScenarios(page: Page) {
  await page.getByRole("button", { name: "Workbench", exact: true }).click();
  await page.getByRole("button", { name: "Scenarios", exact: true }).press("Enter");
  await expect(page.getByRole("heading", { name: "My financial scenarios" })).toBeVisible();
}

async function fillRound(group: Locator, date: string, basis: string, valuation: string, total: string, investment: string) {
  await group.getByLabel("Investment date (optional)").fill(date);
  await group.getByLabel("Valuation basis").selectOption(basis);
  await group.getByLabel("Valuation", { exact: true }).fill(valuation);
  await group.getByLabel("Total round size").fill(total);
  await group.getByLabel("Investor’s investment").fill(investment);
}

test("a private scenario preserves decimal inputs, dated returns and concurrent revisions on desktop and phone", async ({ page, browser, request, baseURL }) => {
  test.setTimeout(65000);
  const loopback = (url: string) => ["127.0.0.1", "localhost", "[::1]"].includes(new URL(url).hostname);
  if (!baseURL || !loopback(baseURL)) throw new Error("Use a loopback fixture workspace.");
  const root = fileURLToPath(new URL("../../..", import.meta.url));
  const config = JSON.parse(execFileSync("supabase", ["status", "-o", "json"], {
    cwd: root, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"],
  }));
  if (!loopback(config.API_URL)) throw new Error("Use a disposable local backend.");
  const login = JSON.parse(readFileSync(process.env.SCOUT_LOCAL_LOGIN || root + "/.scout-local/demo/login.json", "utf8"));
  const headers = { apikey: config.SECRET_KEY };
  async function createAnalyst() {
    const email = `scenario-${randomUUID()}@scout.invalid`, password = randomUUID();
    const created = await request.post(config.API_URL + "/auth/v1/admin/users", { headers, data: { email, password, email_confirm: true } });
    expect(created.status()).toBe(200);
    const membership = await request.post(config.API_URL + "/rest/v1/workspace_members", {
      headers, data: { workspace_id: login.workspace_id, user_id: (await created.json()).id, role: "analyst" },
    });
    expect(membership.status()).toBe(201);
    return { email, password };
  }
  const author = await createAnalyst();
  const title = "Private optical expansion " + randomUUID().slice(0, 8);
  await page.setViewportSize({ width: 1280, height: 720 });
  await signIn(page, baseURL, author.email, author.password);
  await page.getByRole("navigation").getByRole("link", { name: "Companies", exact: true }).click();
  await page.getByRole("link", { name: "Example Optics", exact: true }).first().click();
  const profileUrl = page.url();
  await openScenarios(page);
  await page.getByRole("button", { name: "New scenario" }).click();
  await page.getByLabel("Scenario name").fill(title);
  await expect(page.getByLabel("Currency (ISO code)")).toHaveValue("INR");
  await fillRound(page.getByRole("group", { name: "Entry round", exact: true }), "2024-01-01", "pre_money", "800", "200", "100");
  await page.getByRole("button", { name: "Add follow-on round" }).click();
  await fillRound(page.getByRole("group", { name: "Follow-on round 1", exact: true }), "2024-12-31", "post_money", "2500", "500", "150");
  const exit = page.getByLabel("Company equity value at exit");
  await exit.fill("5000");
  await page.getByLabel("Exit date (optional)").fill("2025-12-31");
  await page.getByRole("button", { name: "Calculate return" }).press("Enter");
  const metrics = page.getByRole("region", { name: "Calculated scenario results" });
  const metric = (label: string) => metrics.getByText(label, { exact: true }).locator("+ dd");
  await expect(metric("Total invested")).toHaveText("INR 250");
  await expect(metric("Gross proceeds")).toHaveText("INR 700");
  await expect(metric("Gross MOIC")).toHaveText("2.8×");
  await expect(metric("Dated IRR")).toHaveText("100%");
  await expect(metric("Ownership at exit")).toHaveText("14%");
  await expect(metrics.getByRole("row", { name: /^Follow-on 1 / }).getByRole("cell")).toHaveText(["INR 2000", "INR 2500", "10%", "8%", "14%"]);
  await page.getByRole("button", { name: "Save private scenario" }).click();
  await expect(page.getByText(/^Revision 1 of 1/)).toBeVisible();

  const phoneContext = await browser.newContext({ viewport: { width: 360, height: 740 } });
  const phone = await phoneContext.newPage();
  try {
    await signIn(phone, baseURL, author.email, author.password);
    await phone.getByRole("button", { name: "Open navigation" }).click();
    await phone.getByRole("navigation").getByRole("link", { name: "Companies", exact: true }).click();
    await phone.getByRole("link", { name: "Example Optics", exact: true }).first().click();
    await openScenarios(phone);
    await phone.getByRole("button", { name: title }).click();
    await expect(phone.getByText(/^Revision 1 of 1/)).toBeVisible();
    const table = phone.getByRole("region", { name: "Ownership calculations" });
    await table.focus();
    await phone.keyboard.press("End");
    await expect(table).toBeFocused();
    expect(await phone.evaluate(() => document.documentElement.scrollWidth)).toBe(360);
    const heldEdit = phone.getByLabel("Company equity value at exit");
    await heldEdit.fill("7000");

    const precise = "9007199254740993.123456";
    await exit.fill(precise);
    await expect(metrics).toBeHidden();
    await page.getByLabel("Currency (ISO code)").fill("USD");
    await page.getByLabel("Exit date (optional)").fill("");
    await page.getByRole("button", { name: "Save private scenario" }).click();
    await expect(page.getByText(/^Revision 2 of 2/)).toBeVisible();
    await expect(metric("Gross proceeds")).toHaveText("USD 1261007895663739.037284");
    await expect(metric("Dated IRR")).toContainText("an investment date or the exit date is missing");

    await phone.getByRole("button", { name: "Save private scenario" }).press("Enter");
    await expect(phone.getByText("The saved scenario changed. Your edits are still in this form.")).toBeVisible();
    await expect(heldEdit).toHaveValue("7000");
    await phone.getByRole("button", { name: "Discard edits and load latest revision" }).press("Enter");
    await expect(heldEdit).toHaveValue(precise);
    await expect(phone.getByText(/^Revision 2 of 2/)).toBeVisible();
    await phone.getByRole("button", { name: "Previous revision" }).click();
    await expect(phone.getByText(/^Revision 1 of 2.*Read only/)).toBeVisible();
    await expect(heldEdit).toHaveValue("5000");
    await expect(heldEdit).toBeDisabled();
    await phone.getByRole("button", { name: "Latest revision" }).click();
    await expect(heldEdit).toHaveValue(precise);

    await page.reload();
    await openScenarios(page);
    await page.getByRole("button", { name: title }).click();
    await expect(exit).toHaveValue(precise);
    await expect(page.getByLabel("Currency (ISO code)")).toHaveValue("USD");
    await expect(metric("Dated IRR")).toContainText("missing");
  } finally {
    await phoneContext.close();
  }

  const peer = await createAnalyst();
  const peerContext = await browser.newContext();
  try {
    const peerPage = await peerContext.newPage();
    await signIn(peerPage, baseURL, peer.email, peer.password);
    await peerPage.goto(profileUrl);
    await openScenarios(peerPage);
    await expect(peerPage.getByText("No saved scenarios on this page.")).toBeVisible();
    await expect(peerPage.getByRole("button", { name: title })).toHaveCount(0);
  } finally {
    await peerContext.close();
  }
});
