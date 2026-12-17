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

test("Profit & Loss filters and selects report periods outside a form", async ({ page }, testInfo) => {
  const app = new AppPage(page, manifest);
  await app.authenticate("/reports/profit-and-loss");

  const period = page.locator("#report-period-select").getByRole("combobox");
  const list = page.locator("#report-period-select-dropdown");
  await period.click();
  await period.fill("Month");
  await expect(list.getByRole("option")).toHaveText(["This Month", "Last Month"]);

  await period.press("ArrowDown");
  await period.press("ArrowDown");
  await period.press("Enter");
  await expect(page).toHaveURL(url => url.searchParams.get("preset") === "last_month");
  await expect(period).toHaveValue("Last Month");
  await expect(list).toHaveCount(0);
  await app.assertClean(testInfo);
});

test("journal line account searches stay visible and selectable by name and code", async ({ page }) => {
  const app = new AppPage(page, manifest);
  await app.authenticate("/ledger/entries/new");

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

test("Enter chooses the active journal account without submitting the entry", async ({ page }) => {
  const app = new AppPage(page, manifest);
  await app.authenticate("/ledger/entries/new");
  const form = page.locator("#entry-form");
  const memo = form.getByPlaceholder("Description of this entry");
  await memo.fill("Unsaved keyboard selection");
  await page.evaluate(() => {
    document.body.dataset.journalSubmits = "0";
    document.addEventListener("submit", (event) => {
      if (event.target instanceof HTMLFormElement && event.target.id === "entry-form") {
        document.body.dataset.journalSubmits = String(Number(document.body.dataset.journalSubmits) + 1);
      }
    }, true);
  });

  const first = page.locator("#line-account-0-input");
  const list = page.locator("#line-account-0-dropdown");
  const options = list.getByRole("option");
  await first.click();
  // Navigate past the first screen of accounts so the list must follow the active row.
  const eighth = options.nth(7);
  await expect(eighth).toBeAttached();
  const accountId = await eighth.getAttribute("phx-value-id");
  const optionId = await eighth.getAttribute("id");
  expect(accountId).toBeTruthy();
  expect(optionId).toBeTruthy();
  for (let i = 0; i < 8; i++) await first.press("ArrowDown");
  await expect(first).toHaveAttribute("aria-activedescendant", optionId!);
  await expect(first).toBeFocused();
  await expect(eighth).toBeInViewport({ ratio: 1 });
  await expect.poll(() => list.evaluate((el) => el.scrollTop)).toBeGreaterThan(0);
  await expect.poll(() => eighth.evaluate((el) => {
    const other = el.previousElementSibling!;
    return getComputedStyle(el).backgroundColor !== getComputedStyle(other).backgroundColor;
  })).toBe(true);
  await first.press("ArrowUp");
  await expect(first).toHaveAttribute("aria-activedescendant", (await options.nth(6).getAttribute("id"))!);
  await first.press("ArrowDown");
  await expect(first).toHaveAttribute("aria-activedescendant", optionId!);
  await first.press("Enter");
  const chosen = form.locator('input[name="lines[0][account_id]"]');
  await expect(chosen).toHaveValue(accountId!);
  await expect(list).toHaveCount(0);

  const second = page.locator("#line-account-1-input");
  const secondList = page.locator("#line-account-1-dropdown");
  await second.click();
  await second.fill("no-such-account");
  await expect(secondList).toHaveText("No results found");
  await second.press("Enter");
  await expect(second).toBeFocused();
  await expect(form.locator('input[name="lines[1][account_id]"]')).toHaveValue("");
  await second.fill("1200");
  const only = secondList.getByRole("option");
  await expect(only).toHaveCount(1);
  await expect(only).toHaveText("1200 Accounts Receivable");
  const receivablesId = await only.getAttribute("phx-value-id");
  await second.press("Enter");
  await expect(form.locator('input[name="lines[1][account_id]"]')).toHaveValue(receivablesId!);
  await expect(secondList).toHaveCount(0);
  await expect(second).toHaveValue(/1200.*Accounts Receivable/);
  await expect(chosen).toHaveValue(accountId!);
  await expect(memo).toHaveValue("Unsaved keyboard selection");
  await expect(page.locator("body")).toHaveAttribute("data-journal-submits", "0");
});

test("inbox detail links preserve the filtered list through history and reload", async ({ page }, testInfo) => {
  const app = new AppPage(page, manifest);
  const list = "/inbox?type=errors";
  const detail = `/inbox/${manifest.quarantineTaskId}?type=errors`;
  const pane = page.locator("#inbox-detail-pane");
  await app.authenticate(list);
  await page.locator(`#inbox-table-row-${manifest.quarantineTaskId}`).click();
  await expect(page).toHaveURL(detail);
  await expect(pane).toBeVisible();
  await page.goBack();
  await expect(page).toHaveURL(list);
  await expect(pane).toHaveCount(0);
  await page.goForward();
  await expect(page).toHaveURL(detail);
  await expect(pane).toBeVisible();
  await page.reload();
  await expect(page.locator("[data-phx-main]")).toHaveClass(/\bphx-connected\b/);
  await pane.getByTitle("Close", { exact: true }).click();
  await expect(page).toHaveURL(list);
  await expect(pane).toHaveCount(0);
  await app.assertClean(testInfo);
});

test("connector, import, quarantine, and audit review surfaces remain operable", async ({ page }, testInfo) => {
  const app = new AppPage(page, manifest);
  await app.authenticate("/connectors");
  await app.visit("/connectors/configure/stripe");
  await app.visit("/imports");
  await app.visit(`/inbox/${manifest.quarantineTaskId}`);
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
