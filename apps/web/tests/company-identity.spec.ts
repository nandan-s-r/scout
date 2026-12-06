import { expect, test } from "@playwright/test";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

test("review and undo a source-supported company alias", async ({
  page,
  baseURL,
}) => {
  if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(baseURL!).hostname))
    throw new Error("Local test only.");
  const file =
    process.env.SCOUT_LOCAL_LOGIN ||
    fileURLToPath(new URL("../../../.scout-local/login.json", import.meta.url));
  const { email, password } = JSON.parse(readFileSync(file, "utf8"));
  const tag = randomUUID().slice(0, 7),
    alias = "Former Optics " + tag,
    canonical = "Current Photonics " + tag;
  await page.goto("/");
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  async function create(name: string, quote: string) {
    await page
      .getByRole("link", { name: "Companies", exact: true })
      .first()
      .click();
    await page.getByText("Add company from a source", { exact: true }).click();
    const form = page
      .locator("form")
      .filter({
        has: page.getByRole("button", { name: "Create distinct company" }),
      });
    await form.getByLabel("Company name", { exact: true }).fill(name);
    await form
      .getByLabel("Source URL")
      .fill("https://company.example/identity");
    await form.getByLabel("Exact source quote").fill(quote);
    await form
      .getByLabel("Why this quote")
      .fill("Company declaration identifies the name.");
    await form.getByRole("button", { name: "Create distinct company" }).click();
    await expect(
      page.getByRole("heading", { name, exact: true }),
    ).toBeVisible();
  }
  await create(alias, alias + " was the original registered name.");
  await create(canonical, canonical + " was formerly known as " + alias + ".");
  await page.getByRole("button", { name: "Identity", exact: true }).click();
  await page.getByText("Review a possible duplicate", { exact: true }).click();
  await page.getByLabel("Other company name").fill(alias);
  await page.getByRole("button", { name: "Find records" }).click();
  await page
    .getByRole("combobox", { name: "Candidate record", exact: true })
    .selectOption({ index: 1 });
  for (const label of [
    "Canonical record evidence",
    "Candidate record evidence",
  ]) {
    const picker = page
      .locator("details")
      .filter({
        has: page
          .locator("summary")
          .filter({ hasText: label + " · 0 selected" }),
      })
      .last();
    await picker.locator("summary").first().click();
    await picker.getByRole("checkbox").first().check();
  }
  await page
    .getByLabel("Reason these records identify")
    .fill("Corporate notice explicitly records the change of name.");
  await page.getByRole("button", { name: "Link identities" }).click();
  await expect(
    page.getByText("Corporate notice explicitly records the change of name.", {
      exact: true,
    }),
  ).toBeVisible();
  await page.getByRole("button", { name: "Evidence", exact: true }).click();
  await page.getByText("Evidence from linked records", { exact: true }).click();
  await expect(
    page.getByText(alias + " was the original registered name.", {
      exact: true,
    }),
  ).toBeVisible();
  await page.getByRole("button", { name: "Identity", exact: true }).click();
  await page.getByText("Undo this link", { exact: true }).click();
  await page
    .getByLabel("Reason for removing")
    .fill("The original legal filing needs another review.");
  await page.getByRole("button", { name: "Remove identity link" }).click();
  await expect(
    page.getByText(/Removed .*The original legal filing/),
  ).toBeVisible();
});
