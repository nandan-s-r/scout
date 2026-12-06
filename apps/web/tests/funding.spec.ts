import { expect, test } from "@playwright/test";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

test("record a sourced closing and attach a conflicting second report for review", async ({
  page,
  baseURL,
}) => {
  if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(baseURL!).hostname))
    throw new Error("Local test only");
  const file =
    process.env.SCOUT_LOCAL_LOGIN ||
    fileURLToPath(new URL("../../../.scout-local/login.json", import.meta.url));
  const { email, password } = JSON.parse(readFileSync(file, "utf8"));
  const company = "Funding fixture " + randomUUID().slice(0, 8);
  await page.goto("/");
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await page
    .getByRole("link", { name: "Companies", exact: true })
    .first()
    .click();
  await page.getByText("Add company from a source", { exact: true }).click();
  const startup = page
    .locator("form")
    .filter({
      has: page.getByRole("button", { name: "Create distinct company" }),
    });
  await startup.getByLabel("Company name", { exact: true }).fill(company);
  await startup.getByLabel("Source URL").fill("https://firm.example/company");
  await startup.getByLabel("Exact source quote").fill(company);
  await startup.getByLabel("Why this quote").fill("Official company record.");
  await startup
    .getByRole("button", { name: "Create distinct company" })
    .click();
  await page.getByRole("button", { name: "Funding", exact: true }).click();
  await page.getByRole("button", { name: "Add funding report" }).click();
  async function add(phrase: string, submit: string) {
    const form = page
      .locator("form")
      .filter({ has: page.getByRole("button", { name: submit }) });
    await form.getByLabel("Source URL").fill("https://fund.example/news");
    await form
      .getByLabel("Exact source quote")
      .fill(
        company +
          " closed " +
          phrase +
          " seed equity on 2026-01-17 from Photon Fund.",
      );
    await form
      .getByRole("combobox", { name: "Instrument", exact: true })
      .selectOption("equity");
    await form.getByLabel("Reported event date").fill("2026-01-17");
    await form.getByLabel("Amount quoted for this event").fill(phrase);
    await form
      .getByRole("combobox", { name: "Amount describes", exact: true })
      .selectOption("individual_closing");
    await form.getByLabel("Reported round or award label").fill("seed");
    await form.getByLabel("Reported funder or investor").fill("Photon Fund");
    await form.getByRole("button", { name: submit }).click();
  }
  await add("INR 1.25 crore", "Record distinct event");
  await expect(
    page.getByText("INR 1.25 crore · INR 12500000", { exact: true }),
  ).toBeVisible();
  await page
    .getByRole("button", { name: /2026-01-17.*seed.*reported/i })
    .click();
  await expect(
    page.getByRole("link", { name: "Open cited source" }),
  ).toHaveAttribute("href", "https://fund.example/news");
  await page
    .getByRole("button", { name: "Add another report to this event" })
    .click();
  await add("INR 1.5 crore", "Attach report to this event");
  await expect(
    page.getByRole("button", { name: /2026-01-17.*seed.*conflicting/i }),
  ).toBeVisible();
  await expect(page.getByText("Unknown", { exact: true })).toHaveCount(2);
});
