import { test, expect } from "@playwright/test";
import { randomUUID } from "node:crypto";
import { readFile } from "node:fs/promises";

test("create, cite, revise and download a private investment memo", async ({ page, baseURL }) => {
  if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(baseURL!).hostname))
    throw new Error("Local fixture only");
  const login = JSON.parse(await readFile(process.env.SCOUT_LOCAL_LOGIN!, "utf8"));
  await page.goto("/");
  await page.getByLabel("Work email").fill(login.email);
  await page.getByLabel("Password", { exact: true }).fill(login.password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await page.getByRole("link", { name: "Companies", exact: true }).click();
  const directory = page.locator("section").filter({ has: page.getByRole("heading", { name: "Company directory" }) });
  await directory.getByRole("link", { name: "Example Optics", exact: true }).click();
  await page.getByRole("button", { name: "Workbench", exact: true }).click();
  const title = "Optics diligence " + randomUUID().slice(0, 8);
  await page.getByRole("button", { name: "New memo", exact: true }).click();
  const dialog = page.getByRole("dialog");
  await dialog.getByLabel("Memo title").fill(title);
  await dialog.getByLabel("Memo section").selectOption("technology");
  const technology = dialog.getByLabel("Technology · analyst interpretation");
  await technology.fill("Ask for a measured link budget. ");
  await dialog.getByText("Choose cited evidence", { exact: true }).click();
  await dialog.getByLabel("Find evidence field").fill("product.description");
  await dialog.getByRole("button", { name: "Filter evidence fields" }).click();
  await dialog.getByRole("button", { name: "Add product description to memo" }).first().click();
  await dialog.getByRole("button", { name: "Insert citation in section" }).click();
  await expect(technology).toHaveValue(/\[\[[0-9a-f-]{36}\]\]/);
  await dialog.getByRole("button", { name: "Save memo revision" }).click();
  await expect(page.getByRole("heading", { name: title })).toBeVisible();
  const cite = page.getByRole("button", { name: "Read citation 1" });
  await cite.click();
  await expect(page.locator('li[id^="memo-proof-"]:focus')).toContainText("product description");
  await expect(page.getByRole("link", { name: "View cited source" })).toHaveAttribute(
    "href",
    /^https?:\/\//,
  );
  await page.getByRole("button", { name: "Revise memo" }).click();
  await dialog.getByLabel("Memo section").selectOption("risks");
  await dialog
    .getByLabel("Risks · analyst interpretation")
    .fill("Evidence for independent deployment is pending.");
  await dialog.getByRole("button", { name: "Save memo revision" }).click();
  await expect(page.getByText(/Revision 2 of 2/)).toBeVisible();
  await page.reload();
  await page.getByRole("button", { name: "Workbench", exact: true }).click();
  await page.getByRole("button", { name: title, exact: true }).click();
  await expect(
    page.getByText("Evidence for independent deployment is pending.", { exact: true }),
  ).toBeVisible();
  const phone = await page.context().newPage();
  await phone.setViewportSize({ width: 390, height: 844 });
  await phone.goto(page.url());
  await phone.getByRole("button", { name: "Workbench", exact: true }).click();
  await phone.getByRole("button", { name: title, exact: true }).click();
  await phone.getByRole("button", { name: "Revise memo" }).click();
  const mobileEditor = phone.getByRole("dialog");
  const bounds = await mobileEditor.boundingBox();
  expect(bounds!.x).toBeGreaterThanOrEqual(0);
  expect(bounds!.x + bounds!.width).toBeLessThanOrEqual(390);
  await mobileEditor.getByLabel("Memo section").selectOption("recommendation");
  await mobileEditor
    .getByLabel("Analyst recommendation · analyst interpretation")
    .fill("Keep as watchlist candidate.");
  await page.getByRole("button", { name: "Revise memo" }).click();
  await dialog.getByLabel("Memo section").selectOption("diligence_questions");
  await dialog
    .getByLabel("Diligence questions · analyst interpretation")
    .fill("Who independently reproduced the result?");
  await dialog.getByRole("button", { name: "Save memo revision" }).click();
  await expect(page.getByText(/Revision 3 of 3/)).toBeVisible();
  await mobileEditor.getByRole("button", { name: "Save memo revision" }).click();
  await expect(mobileEditor.getByRole("alert")).toContainText("Your edits are still here");
  await expect(mobileEditor.getByLabel("Analyst recommendation · analyst interpretation")).toHaveValue(
    "Keep as watchlist candidate.",
  );
  phone.once("dialog", (confirm) => confirm.accept());
  await mobileEditor.getByRole("button", { name: "Load latest revision" }).click();
  await expect(phone.getByText(/Revision 3 of 3/)).toBeVisible();
  await phone.close();

  await page.getByText("Revision history", { exact: true }).click();
  await page.getByRole("button", { name: "Open revision 1" }).click();
  await expect(page.getByText(/Revision 1 of 3/)).toBeVisible();
  const [download] = await Promise.all([
    page.waitForEvent("download"),
    page.getByRole("button", { name: "Download memo" }).click(),
  ]);
  const output = await readFile((await download.path())!, "utf8");
  expect(output).toContain(title);
  expect(output).toContain("Ask for a measured link budget. [1]");
  expect(output).toContain("Evidence appendix");
  expect(output).toContain("https://");
  expect(output).not.toContain("independent deployment is pending");
});
