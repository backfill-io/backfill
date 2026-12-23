# Bookkeeping with Backfill

Sign in with the account created by your instance operator. Select the company
you want to work on before entering or reviewing transactions. For local owner
setup and account recovery, see the [authentication guide](../security/native-authentication.md).

## Enter and review activity

Use invoices for customer sales, vendor bills for amounts owed, and the
corresponding payment entry when money changes hands. Review the date,
currency, amounts and accounts before saving. The ledger explorer shows the
journal entries produced by posting policies, including reversals and
corrections. Open an account register to inspect its individual transactions.

A bank connection is optional. An administrator can configure
[Stripe Financial Connections](../operations/financial_connections_webhooks.md)
for automated feeds. Backfill uses the Stripe transaction ID within each
bank account to recognize repeat deliveries. Refreshes preserve your
categorization and leave posted and reconciled entries unchanged.

Two identical purchases with different IDs appear separately. After you
re-link a bank, a new entry that resembles one from the previous connection
can show **Possible duplicate**. Open it and select **Review earlier
transaction** to compare the entries. Check your statement before posting,
especially when the feed overlaps a CSV import or manual entry. Use
**Exclude** on a pending entry if you confirm it is a duplicate.

Use **Vendors → Export** to download the filtered vendor directory. The CSV
uses the vendor list columns and excludes tax identifiers and raw metadata.
Use `vendor_id` to match the vendor in the source system and `id` to identify
the record in Backfill.

## Reconcile and report

Use the finance inbox to review documents, matches and posting failures.
Confirm the source document and amounts before committing a suggested result.
Reconcile bank accounts against the statement for the period. Compare the
trial balance, balance sheet and income statement at the same cutoff date.
Drill into account balances to investigate differences before closing the period.

To practice with synthetic invoices, expenses and accounts, follow the
[local demo instructions](../../README.md#try-it-locally).

### Review Form 1099 payments

Select **1099 Vendor** on the vendor record to include completed bill payments
and approved expenses for that vendor. The report uses the payment or expense
date. Changing the vendor setting also affects earlier years when you run the
report again. An unpaid bill contributes nothing.

In the payment or expense form, **Use vendor setting** defaults included payments
to nonemployee compensation. Choose a specific category for royalties, rent,
attorney gross proceeds or other income. Use nonemployee compensation for an
attorney's service fees. Choose **Exclude from 1099** for a nonreportable
purchase. The report excludes payment cards and transactions identified as
1099-K payments.

Select the payment year in **Financial Reports → Form 1099**. Expand a vendor
to check category totals against their thresholds. The general federal threshold
was $600 in 2025, $2,000 in 2026 and $2,100 in 2027. Royalties and substitute
payments have a $10 threshold and attorney gross proceeds have a $600 threshold.
The report warns when a later year's thresholds are unverified. See the
[IRS instructions](https://www.irs.gov/instructions/i1099mec) and
[2027 adjustment](https://www.irs.gov/irb/2026-48_irb).

Use **W-9 on file** to track receipt of the form. The vendor editor accepts
only the last four digits of a tax ID. Leave this field blank if you do not
need it. Keep the full ID in your secure filing system. The report and PDF
show at most the last four digits. CSV exports leave the TIN column blank.
Review exceptions before filing. Exporting a report does not file a return.
