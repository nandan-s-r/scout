import { test, expect } from "@playwright/test";
import { readFile } from "node:fs/promises";

test("download every authorized claim and restart cleanly if the dossier changes", async ({
  page,
  baseURL,
}) => {
  const company = process.env.SCOUT_EXPORT_TEST_COMPANY;
  test.skip(!company, "Requires the independent 405-claim export fixture");
  if (!["localhost", "127.0.0.1"].includes(new URL(baseURL!).hostname))
    throw new Error("Local fixture only");
  const credentials = JSON.parse(
    await readFile(process.env.SCOUT_LOCAL_LOGIN!, "utf8"),
  );
  await page.goto("/");
  await page.getByLabel("Work email").fill(credentials.email);
  await page.getByLabel("Password", { exact: true }).fill(credentials.password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await expect(page.getByRole("button", { name: "Sign out" })).toBeVisible();
  await page.goto("/#/company/" + company);
  let firstClaim = "",
    changed = false,
    starts = 0;
  await page.route("**/functions/v1/research-export", async (route) => {
    const request = route.request(),
      input = request.postDataJSON();
    if (!input.cursor) starts++;
    if (input.cursor && !changed) {
      const response = await page.request.post(
        request.url().replace("research-export", "analyst-mutate"),
        {
          headers: await request.allHeaders(),
          data: {
            op: "review_claim",
            claim_id: firstClaim,
            status: "disputed",
            reason: "Fixture update during download.",
          },
        },
      );
      expect(response.ok()).toBeTruthy();
      changed = true;
    }
    const response = await route.fetch();
    if (response.ok()) {
      const result = await response.json();
      expect(result.claims.length).toBeLessThanOrEqual(200);
      if (!input.cursor) firstClaim = result.claims[0].claim_id;
    }
    await route.fulfill({ response });
  });
  const ready = page.waitForEvent("download");
  await page.getByRole("button", { name: "Export evidence" }).click();
  const download = await ready;
  expect(download.suggestedFilename()).toBe(
    "scout-profile-" + company + ".json",
  );
  const profile = JSON.parse(await readFile((await download.path())!, "utf8"));
  expect(starts).toBe(2);
  expect(profile.additional_claims_available).toBe(false);
  expect(profile.total_claims).toBe(405);
  expect(
    new Set(profile.claims.map((c: { claim_id: string }) => c.claim_id)).size,
  ).toBe(405);
  expect(profile.claims[0].status).toBe("disputed");
  expect(profile.claims.at(-1).citations[0].quote).toBe(
    "Documented fixture evidence.",
  );
  expect(profile.claims.at(-1).event_date).toBe("2026-08-01");
});
