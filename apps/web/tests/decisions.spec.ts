import { test, expect } from "@playwright/test";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { randomUUID } from "node:crypto";

test("decision history, reviewed technical evidence and research preflight persist", async ({
  page,
  baseURL,
}) => {
  if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(baseURL!).hostname))
    throw new Error("Local smoke tests require a loopback URL.");
  const filename =
    process.env.SCOUT_LOCAL_LOGIN ||
    fileURLToPath(new URL("../../../.scout-local/login.json", import.meta.url));
  const { email, password } = JSON.parse(readFileSync(filename, "utf8"));
  await page.goto("/");
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await page.getByRole("link", { name: "Companies", exact: true }).click();
  await page
    .getByRole("link", { name: "Example Optics", exact: true })
    .first()
    .click();
  await page.getByRole("button", { name: "Decisions", exact: true }).click();
  await page.getByRole("button", { name: "New decision" }).click();
  const rationale = "Check measured power at load " + randomUUID().slice(0, 8);
  await page.getByLabel("Decision rationale").fill(rationale);
  await page.getByLabel("Decision label").selectOption("revisit");
  const reasonTag = 'power "measurement"';
  await page.getByLabel("Reason tags").fill(reasonTag);
  await page.getByLabel("Research as of", { exact: true }).fill("2026-11-27");
  await page
    .getByLabel("Revisit trigger")
    .fill("Independent power measurement");
  await page
    .getByText("Decision evidence · 0 selected", { exact: true })
    .click();
  await page.getByLabel("Filter evidence fields").fill("product description");
  await page
    .getByLabel("Decision evidence · product description")
    .first()
    .check();
  await page.getByRole("button", { name: "Record decision" }).click();
  await expect(page.getByText(rationale, { exact: true })).toBeVisible();
  await page.getByText("Filter decisions", { exact: true }).click();
  await page.getByLabel("Decision author").selectOption({ label: "You" });
  await page.getByLabel("Exact reason tag").fill(reasonTag);
  await page.getByLabel("Research as of, from").fill("2026-11-27");
  await page.getByLabel("Research as of, through").fill("2026-11-27");
  await page.getByLabel("Decision status").selectOption("revisit");
  await page.getByRole("button", { name: "Apply filters" }).click();
  await expect(page.getByText(rationale, { exact: true })).toBeVisible();
  await page.getByLabel("Decision status").selectOption("pass");
  await page.getByRole("button", { name: "Apply filters" }).click();
  await expect(page.getByText("No visible decisions match these filters.")).toBeVisible();
  await page.getByRole("button", { name: "Research profile" }).click();
  await expect(
    page.getByRole("heading", { name: "Prior investment decisions" }),
  ).toBeVisible();
  await expect(page.getByText(rationale, { exact: true })).toBeVisible();
  await page.getByRole("button", { name: "Use saved evidence" }).click();
  await page.getByRole("button", { name: "Technical proof" }).click();
  const dimension = page
    .locator("details")
    .filter({ has: page.getByText("Measured performance", { exact: true }) })
    .first();
  await dimension.locator("summary").first().click();
  await dimension
    .getByRole("button", { name: "Assess measured performance" })
    .click();
  const question =
    "What is the reported test temperature? " + randomUUID().slice(0, 8);
  await dimension.getByLabel("Evidence status").selectOption("unknown");
  await dimension.getByLabel("Evidence basis").selectOption("undetermined");
  await dimension
    .getByLabel("Analyst interpretation")
    .fill("The product description gives no measurement conditions.");
  await dimension.getByLabel("Next diligence question").fill(question);
  await dimension
    .getByRole("button", { name: "Save technical assessment" })
    .click();
  const unresolved = page
    .locator("section")
    .filter({ has: page.getByRole("heading", { name: "Unresolved tests" }) });
  await expect(unresolved.getByText(question, { exact: false })).toBeVisible();
  await page.reload();
  await page.getByRole("button", { name: "Technical proof" }).click();
  await expect(unresolved.getByText(question, { exact: false })).toBeVisible();
});
