import { test, expect } from "@playwright/test";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { randomUUID } from "node:crypto";

const filename =
  process.env.SCOUT_LOCAL_LOGIN ||
  fileURLToPath(new URL("../../../.scout-local/login.json", import.meta.url));
test("an analyst can submit, cancel, search stored companies and maintain a shortlist", async ({
  page,
  baseURL,
}) => {
  if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(baseURL!).hostname))
    throw new Error("Local smoke tests require a loopback URL.");
  const { email, password } = JSON.parse(readFileSync(filename, "utf8"));
  await page.goto("/");
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await expect(
    page.getByRole("heading", { name: "Scouting desk" }),
  ).toBeVisible();
  const suffix = randomUUID().slice(0, 8);
  const title = "Photonics browser check " + suffix;
  await expect(page.getByLabel("Research depth").locator('option[value="deep_diligence"]')).toBeDisabled();
  await page.getByLabel("Research query").fill(title);
  await page.getByLabel(/^Sector/).fill("Photonics");
  await page.getByLabel(/^Subtheme/).fill("Optical interconnects");
  await page.getByRole("button", { name: "Run discovery" }).click();
  await expect(page.getByRole("heading", { name: title })).toBeVisible();
  await page.reload();
  await expect(page.getByText("Photonics", { exact: true })).toBeVisible();
  await expect(page.getByText("Optical interconnects", { exact: true })).toBeVisible();
  await page.getByRole("button", { name: "Cancel job" }).click();
  await expect(page.getByText("cancelled", { exact: true })).toBeVisible();
  await page.getByRole("link", { name: "Research queue", exact: true }).click();
  await expect(page.getByRole("heading", { name: "Worker availability" })).toBeVisible();
  await expect(page.getByText("Last successful source collection", { exact: true })).toBeVisible();
  await page.getByRole("link", { name: "Scouting desk" }).click();
  await page.getByRole("button", { name: "Stored search" }).click();
  await page.getByLabel("Company name").fill("No matching company " + suffix);
  await page.getByRole("button", { name: "Search companies" }).click();
  await expect(
    page.getByText("No stored company names or cited technology fields match this search."),
  ).toBeVisible();
  await page.getByLabel("Company name or technology", { exact: true }).fill("optical interconnects");
  await page.getByRole("button", { name: "Search companies" }).click();
  const matchedCompany = page.getByRole("row").filter({ has: page.getByRole("link", { name: "Example Optics", exact: true }) });
  await matchedCompany.getByText(/^Matched /).click();
  await expect(matchedCompany.getByRole("link", { name: "View source" })).toHaveAttribute("href", /^https:\/\/(optics|source)\.example\//);
  await page.getByRole("link", { name: "Shortlists", exact: true }).click();
  const listName = "Browser smoke " + suffix;
  await page.getByLabel("List name").fill(listName);
  await page.getByRole("button", { name: "Create list" }).click();
  await expect(page.getByRole("button", { name: listName })).toBeVisible();
  await page.reload();
  await page.getByRole("button", { name: listName }).click();
  await expect(
    page.getByText("Add companies from their profile pages."),
  ).toBeVisible();
  await page.getByRole("link", { name: "Outreach drafts" }).click();
  await page.getByRole("button", { name: "New draft" }).click();
  await expect(page.getByLabel("Message goal")).toBeVisible();
  await page.getByRole("link", { name: "Operations" }).click();
  await expect(page.getByText("Local worker", { exact: true })).toBeVisible();
  await expect(
    page.getByRole("heading", { name: "Administrative audit log" }),
  ).toBeVisible();
  await expect(
    page.getByText("worker registered", { exact: true }).first(),
  ).toBeVisible();
  await page.setViewportSize({ width: 390, height: 844 });
  await page.getByRole("button", { name: "Open navigation" }).click();
  await page.getByRole("link", { name: "Companies", exact: true }).click();
  await expect(
    page.getByRole("heading", { name: "Companies", exact: true }),
  ).toBeVisible();
  await expect(page.getByRole("alert")).toHaveCount(0);
  expect(
    await page.evaluate(
      () => document.documentElement.scrollWidth <= innerWidth,
    ),
  ).toBe(true);
  await page.getByRole("button", { name: "Open navigation" }).click();
  await page.getByRole("button", { name: "Sign out" }).click();
  await expect(
    page.getByRole("heading", { name: "Sign in to Scout" }),
  ).toBeVisible();
});

test("fixture company exposes grounded evidence, reviews and private follow-ups", async ({
  page,
  baseURL,
}) => {
  if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(baseURL!).hostname))
    throw new Error("Local smoke tests require a loopback URL.");
  const { email, password } = JSON.parse(readFileSync(filename, "utf8"));
  await page.goto("/");
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await page.getByRole("link", { name: "Research queue", exact: true }).click();
  await page.getByRole("link", { name: "optical interconnects", exact: true }).first().click();
  await expect(page.getByRole("heading", { name: "Research plan" })).toBeVisible();
  await expect(page.getByText("Evidence questions", { exact: true })).toBeVisible();
  await page.getByRole("link", { name: "Companies", exact: true }).click();
  await page
    .getByRole("link", { name: "Example Optics", exact: true })
    .first()
    .click();
  await expect(
    page.getByRole("heading", { name: "Example Optics" }),
  ).toBeVisible();
  await page.getByRole("button", { name: "Evidence", exact: true }).click();
  const description = page
    .getByRole("button", { name: /product description/i })
    .first();
  await description.click();
  await expect(page.locator("blockquote").first()).toBeVisible();
  await expect(
    page.getByRole("link", { name: "Open original source" }).first(),
  ).toHaveAttribute("href", /^https?:/);
  const reason = "Browser source review " + randomUUID().slice(0, 8);
  await page.getByLabel("Reason", { exact: true }).fill(reason);
  await page.getByRole("button", { name: "Save review" }).click();
  await expect(page.getByText(reason, { exact: true })).toBeVisible();
  await page.getByRole("button", { name: "Notes", exact: true }).click();
  const note = "Check optical testing " + randomUUID().slice(0, 8);
  await page.getByLabel("New note").fill(note);
  await page.getByRole("button", { name: "Save note" }).click();
  await expect(page.getByText(note, { exact: true })).toBeVisible();
  const next = "Review the technical paper " + randomUUID().slice(0, 8);
  await page.getByLabel("Next action").fill(next);
  await page.getByRole("button", { name: "Add task" }).click();
  await page.getByLabel(next, { exact: true }).click();
  await expect(page.getByLabel(next, { exact: true })).toBeChecked();
  await page.reload();
  await page.getByRole("button", { name: "Notes", exact: true }).click();
  await expect(page.getByLabel(next, { exact: true })).toBeChecked();
});
