import { expect, test } from "@playwright/test";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

test("an administrator can issue a worker credential and invalidate it by rotating", async ({page, request, baseURL}) => {
  if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(baseURL!).hostname))
    throw new Error("Use a local development site for credential tests.");
  const file = process.env.SCOUT_LOCAL_LOGIN || fileURLToPath(new URL("../../../.scout-local/login.json", import.meta.url));
  const { email, password } = JSON.parse(readFileSync(file, "utf8"));
  await page.goto("/");
  await page.getByLabel("Work email").fill(email);
  await page.getByLabel("Password").fill(password);
  await page.getByRole("button", {name:"Sign in"}).click();
  await page.getByRole("link", {name:"Operations",exact:true}).click();
  const name = "Credential drill " + randomUUID().slice(0, 8);
  await page.getByLabel("Worker name").fill(name);
  await page.getByRole("button", {name:"Register worker"}).click();
  const input = page.getByLabel("Token for " + name);
  await expect(input).toBeVisible();
  const previous = await input.inputValue();
  await page.getByRole("button", {name:"Close token"}).click();
  const row = page.getByRole("row").filter({hasText:name});
  await expect(row.getByText("Never connected", {exact:true})).toBeVisible();
  await row.getByRole("button", {name:"Rotate token"}).click();
  await row.getByRole("button", {name:"Replace token"}).click();
  await expect(input).toBeVisible();
  const replacement = await input.inputValue();
  const control = new URL("/functions/v1/worker-control", process.env.SCOUT_LOCAL_API_URL || "http://127.0.0.1:54421");
  if (!["localhost", "127.0.0.1"].includes(control.hostname)) throw new Error("Use a loopback worker endpoint");
  const validate = async (token: string) => {
    const response = await request.post(control.toString(), {
      headers: { authorization: "Bearer " + token }, data: {}
    });
    return response.status();
  };
  // An invalid operation with a valid credential reaches request validation without claiming a job.
  expect(await validate(previous)).toBe(401);
  expect(await validate(replacement)).toBe(400);
  await page.getByRole("button", {name:"Close token"}).click();
  await expect(input).toHaveCount(0);
});
