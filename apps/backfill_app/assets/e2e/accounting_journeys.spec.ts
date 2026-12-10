// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import AxeBuilder from "@axe-core/playwright";
import { expect, test } from "@playwright/test";
import { AppPage, loadManifest } from "./support/app_page";

const manifest = loadManifest();

test("scenario company reconciles through invoice, ledger, and reports UI", async ({ page }, testInfo) => {
  const app = new AppPage(page, manifest);
  await app.authenticate("/dashboard");
  await expect(page).toHaveURL(/\/dashboard$/);

  await app.visit("/onboarding");

  await app.visit(`/invoices/${manifest.invoiceId}`);
  await expect(page.locator("main")).toContainText("120.00");

  await app.visit(
    `/banking/${manifest.bankAccountId}/transactions/${manifest.bankTransactionId}`,
  );
  await page
    .locator('#detail-pane select[name="transaction_type"]')
    .selectOption("expense");
  const accountInput = page.locator("#detail-account-select-input");
  const accountListbox = page.locator("#detail-account-select-dropdown");
  await accountInput.click();
  await expect(accountListbox).toBeVisible();
  await accountInput.pressSequentially(manifest.expenseAccountName, { delay: 20 });
  const accountOption = accountListbox
    .getByRole("option")
    .filter({ hasText: manifest.expenseAccountName })
    .first();
  await expect(accountOption).toBeVisible();
  await accountOption.click();
  await page.locator('textarea[name="category"]').fill("Browser-reviewed supplies");
  await page.getByRole("button", { name: "Save & Post" }).click();
  await expect(page).toHaveURL(
    new RegExp(`/banking/${manifest.bankAccountId}(?:\\?status=pending)?$`),
    { timeout: 40_000 },
  );
  await expect(page.getByRole("link", { name: /Posted 1/ })).toBeVisible();

  await app.visit("/ledger");
  await app.visit("/reports/profit-and-loss");
  await app.visit("/reports/balance-sheet");
  await app.visit("/reports/cash-flow");
  await app.visit("/reports/ar-aging");
  await app.visit("/reports/ap-aging");

  await app.assertClean(testInfo);
});

test("journal line account searches stay visible and selectable by name and code", async ({ page }) => {
  const app = new AppPage(page, manifest);
  await app.authenticate("/ledger?action=new");

  for (const [index, search, account] of [
    [0, "operating ca", "1000 Operating Cash"],
    [1, "1200", "1200 Accounts Receivable"],
  ] as const) {
    const picker = page.locator(`#line-account-${index}`);
    const input = picker.getByRole("combobox");
    await input.click();
    await input.fill(search);

    const options = page.locator(`#line-account-${index}-dropdown`).getByRole("option");
    await expect(options).toHaveCount(1);
    await expect(options).toHaveText(account);
    await expect(options).toBeInViewport();
    await options.click();
    await expect(picker.locator('input[type="hidden"]')).toHaveValue(/.+/);
  }
  await expect(page.locator("#entry-form")).toBeVisible();
});

test("connector, import, quarantine, and audit review surfaces remain operable", async ({ page }, testInfo) => {
  const app = new AppPage(page, manifest);
  await app.authenticate("/connectors");
  await app.visit("/connectors/configure/stripe");
  await app.visit("/imports");
  await app.visit(`/inbox?id=${manifest.quarantineTaskId}`);
  await expect(page.locator("#inbox-import-error-guidance")).toBeVisible();
  await expect(page.locator("#inbox-import-replay-retired")).toContainText(
    "This historical GL mutation remains available for review but cannot be replayed without authenticated host evidence",
  );
  await expect(page.locator("#inbox-import-open-resubmit")).toHaveCount(0);
  await expect(page.getByRole("button", { name: /Retry (Import|Invoice)/ })).toHaveCount(0);
  await expect(page.locator("#inbox-detail-pane").getByText("Open", { exact: true })).toBeVisible();

  const rawPayload = page.locator("#inbox-import-error-raw-payload");
  await rawPayload.locator("summary").click();
  await expect(rawPayload).toContainText('"document_type": "invoice"');
  await expect(page.locator("#inbox-detail-pane")).not.toContainText("Retry history");
  await page.locator('#inbox-detail-pane button[title="Close"]').click();
  await expect(page.locator("#inbox-detail-pane")).toHaveCount(0);

  await page.locator(`#inbox-table-row-${manifest.quarantineTaskId} input[type="checkbox"]`).check();
  await expect(page.locator('button[phx-click="bulk_retry"]')).toHaveCount(0);
  await expect(page.locator('button[phx-click="bulk_resolve"]')).toBeVisible();
  await expect(page.locator('button[phx-click="bulk_dismiss"]')).toBeVisible();

  await app.visit("/audit-log");
  await app.assertClean(testInfo);
});

test("critical financial surfaces pass accessibility smoke checks", async ({ page }, testInfo) => {
  const app = new AppPage(page, manifest);
  await app.authenticate("/dashboard");

  for (const path of ["/dashboard", "/invoices", "/reports/balance-sheet"]) {
    await app.visit(path);
    const result = await new AxeBuilder({ page }).analyze();
    const blocking = result.violations.filter((violation) =>
      ["serious", "critical"].includes(violation.impact || ""),
    );
    expect(blocking, `${path}: ${JSON.stringify(blocking, null, 2)}`).toEqual([]);
  }

  await app.assertClean(testInfo);
});

test("selected report layout matches the reviewed visual baseline", async ({ page }, testInfo) => {
  const app = new AppPage(page, manifest);
  await app.authenticate("/reports/balance-sheet");
  await page.locator('input[type="date"]').fill("2026-06-30");
  await expect(page.getByText("As of Jun 30, 2026")).toBeVisible();
  await expect(page.getByRole("row", { name: "Total Accounts Receivable 120.00", exact: true })).toBeVisible();
  await expect(page.getByRole("row", { name: "Total Assets 90.00", exact: true })).toBeVisible();
  await expect(page.getByText("Cash-basis financial statements are unavailable.")).toBeVisible();
  await page.getByRole("link", { name: "Home", exact: true }).scrollIntoViewIfNeeded();
  await expect(page).toHaveScreenshot("balance-sheet.png", {
    animations: "disabled",
    fullPage: true,
    mask: [page.locator("time")],
    maxDiffPixelRatio: 0.005,
  });
  await app.assertClean(testInfo);
});
