import { expect, test } from "@playwright/test";
import { readFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { fileURLToPath } from "node:url";

test("manual company creation, shared evidence and private citations survive reload", async ({
  page,
  baseURL,
}) => {
  if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(baseURL!).hostname))
    throw new Error("Local test only.");
  const path =
    process.env.SCOUT_LOCAL_LOGIN ||
    fileURLToPath(new URL("../../../.scout-local/login.json", import.meta.url));
  const { email, password } = JSON.parse(readFileSync(path, "utf8"));
  const company = "Intake Optics " + randomUUID().slice(0, 8);
  await page.goto("/");
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await page.getByRole("link", { name: "Companies", exact: true }).click();
  await page.getByText("Add company from a source", { exact: true }).click();
  const create = page
    .locator("form")
    .filter({
      has: page.getByRole("button", { name: "Create distinct company" }),
    });
  await create.getByLabel("Company name", { exact: true }).fill(company);
  await create.getByLabel("Source URL").fill("https://optics.example/registry");
  await create
    .getByLabel("Exact source quote")
    .fill(company + " is the name on the registry.");
  await create
    .getByLabel("Why this quote")
    .fill("Registered name matches the selected entity.");
  await create.getByRole("button", { name: "Create distinct company" }).click();
  await expect(
    page.getByRole("heading", { name: company, exact: true }),
  ).toBeVisible();
  await page.getByRole("button", { name: "Evidence", exact: true }).click();
  const quote =
    "Private notebook optical measurement " + randomUUID().slice(0, 8);
  await page.getByText("Add cited evidence", { exact: true }).click();
  const intake = page
    .locator("form")
    .filter({ has: page.getByLabel("Evidence visibility") });
  await intake
    .getByLabel("Product description", { exact: true })
    .fill("Optical measurement");
  await intake
    .getByLabel("Source URL")
    .fill("https://optics.example/measurement");
  await intake.getByLabel("Exact source quote").fill(quote);
  await intake
    .getByLabel("Why this quote")
    .fill("Working citation for my next review.");
  await intake.getByRole("button", { name: "Save private citation" }).click();
  await expect(
    page.getByText("Private citation saved.", { exact: true }),
  ).toBeVisible();
  await page.getByText("My private evidence journal", { exact: true }).click();
  await expect(page.getByText(quote, { exact: true })).toBeVisible();
  await page.reload();
  await page.getByRole("button", { name: "Evidence", exact: true }).click();
  await page.getByText("Add cited evidence", { exact: true }).click();
  await intake.getByLabel("Evidence visibility").selectOption("team");
  await intake
    .getByLabel("Evidence field")
    .selectOption("headquarters.country");
  await intake.getByLabel("Country code").fill("IN");
  await intake.getByLabel("Source URL").fill("https://optics.example/hq");
  await intake
    .getByLabel("Exact source quote")
    .fill("Our company is headquartered in India.");
  await intake
    .getByLabel("Why this quote")
    .fill("The company explicitly states its headquarters.");
  await intake.getByRole("button", { name: "Record shared evidence" }).click();
  await page.getByRole("button", { name: /headquarters country.*IN/ }).click();
  await expect(
    page.getByText("Our company is headquartered in India.", { exact: true }),
  ).toBeVisible();
  await expect(
    page.getByText(/Analyst-entered citation · observed/),
  ).toBeVisible();
});
