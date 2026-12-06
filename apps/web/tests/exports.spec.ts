import { test, expect } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

test("export the visible company page and cited profile from the current session", async ({
  page,
  baseURL,
}) => {
  if (!["localhost", "127.0.0.1"].includes(new URL(baseURL!).hostname))
    throw new Error("Run against local Scout");
  const credentials =
    process.env.SCOUT_LOCAL_LOGIN ||
    fileURLToPath(new URL("../../../.scout-local/login.json", import.meta.url));
  const { email, password } = JSON.parse(await readFile(credentials, "utf8"));
  await page.goto("/");
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await page.getByRole("link", { name: "Companies", exact: true }).click();
  const csvDownload = page.waitForEvent("download");
  await page.getByRole("button", { name: "Export page as CSV" }).click();
  const csv = await csvDownload;
  expect(csv.suggestedFilename()).toBe("scout-companies.csv");
  expect(await readFile((await csv.path())!, "utf8")).toContain(
    '"Example Optics"',
  );
  await page
    .getByRole("link", { name: "Example Optics", exact: true })
    .first()
    .click();
  const profileDownload = page.waitForEvent("download");
  await page.getByRole("button", { name: "Export evidence" }).click();
  const profile = JSON.parse(
    await readFile((await (await profileDownload).path())!, "utf8"),
  );
  expect(profile.company.name).toBe("Example Optics");
  expect(profile.claims[0].citations[0]).toHaveProperty("url");
});

test("a founder profile preserves a published business contact's exact source", async ({
  page,
  baseURL,
}) => {
  if (!["localhost", "127.0.0.1"].includes(new URL(baseURL!).hostname))
    throw new Error("Run against local Scout");
  const path =
    process.env.SCOUT_LOCAL_LOGIN ||
    fileURLToPath(new URL("../../../.scout-local/login.json", import.meta.url));
  const account = JSON.parse(await readFile(path, "utf8"));
  await page.goto("/");
  await page.getByLabel("Work email").fill(account.email);
  await page.getByLabel("Password", { exact: true }).fill(account.password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await page.getByRole("link", { name: "Companies", exact: true }).click();
  await page
    .getByRole("link", { name: "Example Optics", exact: true })
    .first()
    .click();
  await page.getByRole("button", { name: "People", exact: true }).click();
  await page
    .getByRole("link", { name: "Example Founder", exact: true })
    .first()
    .click();
  await page
    .getByText("Published company inbox · research@example.invalid", {
      exact: true,
    })
    .first()
    .click();
  await expect(
    page
      .getByText("Research correspondence: research@example.invalid", {
        exact: true,
      })
      .first(),
  ).toBeVisible();
  await page.getByRole("button", { name: "Add professional evidence" }).click();
  await page.getByLabel("Record type").selectOption("publication");
  await page.getByLabel("Published detail").fill("Photonic coupling study");
  await page
    .getByLabel("Public source URL")
    .fill("https://optics.example/papers");
  await page
    .getByLabel("Exact quote containing the detail")
    .fill("Example Founder published Photonic coupling study.");
  await page
    .getByLabel("How the source links this detail")
    .fill("The paper names Example Founder as an author.");
  await page.getByRole("button", { name: "Save workspace evidence" }).click();
  await expect(
    page.getByText("Evidence added to the workspace."),
  ).toBeVisible();
  await page.reload();
  await expect(
    page
      .getByText("Publication · Photonic coupling study", { exact: true })
      .first(),
  ).toBeVisible();
});
