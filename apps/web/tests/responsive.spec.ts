import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect, test } from "@playwright/test";

const login = process.env.SCOUT_LOCAL_LOGIN || fileURLToPath(new URL("../../../.scout-local/login.json", import.meta.url));

for (const viewport of [{ width: 360, height: 740 }, { width: 390, height: 844 }, { width: 1280, height: 720 }]) {
  test(`desk to cited company at ${viewport.width} × ${viewport.height}`, async ({ page, baseURL }) => {
    if (!baseURL || !["127.0.0.1", "localhost", "[::1]"].includes(new URL(baseURL).hostname)) {
      throw new Error("Use a local Scout fixture workspace.");
    }
    await page.setViewportSize(viewport);
    const mobile = viewport.width < 761;
    const opener = page.getByRole("button", { name: "Open navigation" });
    const drawer = page.getByRole("dialog", { name: "Workspace navigation" });
    const { email, password } = JSON.parse(readFileSync(login, "utf8"));
    const query = "Optical packaging " + randomUUID().slice(0, 8);
    const noPageOverflow = async () => {
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(viewport.width);
    };
    const navigate = async (name: string) => {
      if (mobile) await opener.click();
      await page.getByRole("navigation").getByRole("link", { name, exact: true }).click();
      if (mobile) await expect(drawer).toBeHidden();
    };

    await page.goto("/");
    await page.getByLabel("Work email").fill(email);
    await page.getByLabel("Password", { exact: true }).fill(password);
    await page.getByRole("button", { name: "Sign in" }).press("Enter");
    await expect(page.getByRole("heading", { name: "Scouting desk" })).toBeVisible();
    await noPageOverflow();
    if (mobile) {
      await page.getByRole("link", { name: "Skip to content" }).focus();
      await page.keyboard.press("Tab");
      await expect(opener).toBeFocused();
      await page.keyboard.press("Enter");
      await expect(drawer.getByRole("button", { name: "Close navigation" })).toBeFocused();
      // Native modal dialogs keep keyboard focus inside even if background code requests focus.
      await page.getByRole("button", { name: "Run discovery" }).focus();
      await expect(drawer.getByRole("button", { name: "Close navigation" })).toBeFocused();
      await page.keyboard.press("Tab");
      await expect(drawer.getByRole("link", { name: "Scout home" })).toBeFocused();
      await page.keyboard.press("Escape");
      await expect(drawer).toBeHidden();
      await expect(opener).toBeFocused();
      await navigate("Scouting desk"); // selecting the current route also dismisses the drawer
      await opener.click();
      await page.setViewportSize({ width: 1280, height: 720 });
      await expect(drawer).toBeHidden();
      await expect(page.getByRole("link", { name: "Research queue", exact: true })).toBeVisible();
      await page.setViewportSize(viewport);
    } else {
      await expect(opener).toBeHidden();
    }

    await page.getByLabel("Research query").fill(query);
    await page.getByLabel(/^Sector/).fill("Photonics");
    await page.getByLabel(/^Subtheme/).fill("Optical packaging");
    await page.getByRole("button", { name: "Run discovery" }).click();
    await expect(page.getByRole("heading", { name: query })).toBeVisible();
    await noPageOverflow();
    await navigate("Research queue");
    await page.getByLabel("Filter by job state").selectOption("queued");
    await page.getByRole("link", { name: query }).click();
    await page.getByRole("button", { name: "Cancel job" }).press("Enter");
    await expect(page.getByText("cancelled", { exact: true })).toBeVisible();
    await navigate("Companies");
    await page.getByRole("link", { name: "Example Optics", exact: true }).first().click();
    await expect(page.getByRole("heading", { name: "Example Optics" })).toBeVisible();
    await noPageOverflow();
    await page.getByRole("button", { name: "Evidence", exact: true }).press("Enter");
    await page.getByRole("button", { name: /product description/i }).first().press("Enter");
    await expect(page.locator("blockquote").first()).toBeVisible();
    await expect(page.getByRole("link", { name: "Open original source" }).first()).toHaveAttribute("href", /^https?:/);
    await noPageOverflow();
    await page.getByRole("button", { name: "Notes", exact: true }).click();
    const note = "Check optical packaging evidence " + randomUUID().slice(0, 8);
    await page.getByLabel("New note").fill(note);
    await page.getByRole("button", { name: "Save note" }).press("Enter");
    await expect(page.getByText(note, { exact: true })).toBeVisible();
    await noPageOverflow();
  });
}
