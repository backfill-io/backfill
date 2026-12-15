# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLive.SourceDocumentsTest do
  use Backfill.DataCase, async: false

  import Backfill.FinanceFixtures
  import Backfill.TenantsFixtures
  import BackfillWeb.ReconciliationFixtures, only: [bank_account!: 1]

  alias Backfill.Actor
  alias Backfill.Domains.Banking
  alias Backfill.Resources.Finance.Payout
  alias BackfillWeb.LedgerExplorerLive.SourceDocuments

  setup do
    tenant = tenant_fixture()
    actor = Actor.new(%{id: Ash.UUID.generate()}, tenant, %{role: :member})
    %{tenant: tenant, actor: actor}
  end

  test "current and historical posting types resolve to the same record as the JE", %{
    tenant: tenant,
    actor: actor
  } do
    memo =
      create_canonical_credit_memo!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "imported-credit",
          document_number: "CM-41",
          currency: "USD",
          total_amount: 15
        },
        tenant: tenant.id
      )

    receipt =
      create_sales_receipt!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "imported-receipt",
          receipt_number: "SR-12",
          currency: "USD",
          total_amount: 25,
          receipt_date: ~D[2026-10-01]
        },
        tenant: tenant.id
      )

    opts = [tenant: tenant.id, actor: actor]

    refs = [
      {"finance.credit_memo", memo.id},
      {"credit_memo", memo.id},
      {"CreditMemo", memo.id},
      {"finance.sales_receipt.manual", receipt.id},
      {"StripeFee", memo.id},
      {"unknown.credit_memo", memo.id},
      {"finance.credit_memo", Ash.UUID.generate()}
    ]

    rows =
      Enum.map(refs, fn {type, id} ->
        %{document_type: type, source_document_id: id, canonical_document_id: id}
      end)

    mismatched = %{hd(rows) | canonical_document_id: receipt.id}
    rows = rows ++ [mismatched]
    links = SourceDocuments.for_activity(rows, opts) |> Enum.map(& &1.source_document)
    memo_link = %{label: "Credit Memo CM-41", path: "/credit-memos/#{memo.id}"}
    receipt_link = %{label: "Sales Receipt SR-12", path: "/sales-receipts/#{receipt.id}"}

    assert links == [memo_link, memo_link, memo_link, receipt_link, nil, nil, nil, nil]
    assert entry_link("finance.credit_memo", memo.id, opts) == memo_link
    assert entry_link("finance.credit_memo", memo.id, tenant: tenant.id, actor: nil) == nil

    assert entry_link("finance.credit_memo", memo.id, tenant: tenant_fixture().id, actor: actor) ==
             nil
  end

  test "source links use payment references and descriptive labels for generated IDs", %{
    tenant: tenant,
    actor: actor
  } do
    payment =
      create_canonical_payment!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            source_id: "processor-42",
            amount: 42,
            currency: "USD",
            status: "completed",
            metadata: %{"reference_number" => "WIRE-42"}
          }
        },
        tenant: tenant.id
      )

    receipt =
      create_sales_receipt!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: "api-" <> String.duplicate("a", 64),
          customer_name: "Baker Supply",
          total_amount: 25,
          receipt_date: ~D[2026-10-01]
        },
        tenant: tenant.id
      )

    opts = [tenant: tenant.id, actor: actor]

    assert entry_link("payment", payment.id, opts) == %{
             label: "Payment WIRE-42",
             path: "/payments/#{payment.id}"
           }

    link = entry_link("finance.sales_receipt", receipt.id, opts)
    assert link.path == "/sales-receipts/#{receipt.id}"
    assert link.label =~ "Baker Supply"
    assert link.label =~ "Oct 01, 2026"
    refute link.label =~ receipt.source_id
  end

  test "historical payment receipt and payout types use the canonical row ID", %{
    tenant: tenant,
    actor: actor
  } do
    payment =
      create_canonical_payment!(
        %{
          tenant_id: tenant.id,
          canonical: %{source_id: "payment-42", amount: 42, currency: "USD", status: "completed"}
        },
        tenant: tenant.id
      )

    payout =
      Ash.create!(
        Payout,
        %{
          tenant_id: tenant.id,
          source_id: "po_42",
          source_system: "stripe",
          currency: "USD",
          amount: 42
        },
        action: :create,
        tenant: tenant.id
      )

    opts = [tenant: tenant.id, actor: actor]

    assert entry_link("PaymentReceipt", payment.id, opts) == %{
             label: "Payment payment-42",
             path: "/payments/#{payment.id}"
           }

    assert entry_link("stripe.payout", payout.id, opts) == %{
             label: "Payout po_42",
             path: "/payouts/#{payout.id}"
           }

    assert entry_link("stripe.transfer", payout.id, opts) == nil
  end

  test "bank transaction links require a readable bank account and a readable transaction", %{
    tenant: tenant,
    actor: actor
  } do
    account = bank_account!(tenant)

    transaction =
      Banking.create_bank_transaction!(
        %{
          tenant_id: tenant.id,
          bank_account_id: account.id,
          source_system: "test",
          source_id: "feed-reference",
          currency: "USD",
          amount: 100,
          posted_at: DateTime.utc_now()
        },
        tenant: tenant.id
      )

    assert entry_link("finance.bank_transaction", transaction.id, tenant: tenant.id, actor: actor) ==
             %{
               label: "Bank Transaction feed-reference",
               path: "/banking/#{account.id}/transactions/#{transaction.id}"
             }

    for scope <- ["finance:read", "banking:read"] do
      assert entry_link("finance.bank_transaction", transaction.id,
               tenant: tenant.id,
               actor: %{actor | scopes: [scope]}
             ) == nil
    end
  end

  defp entry_link(type, id, opts) do
    SourceDocuments.for_entry(
      %{
        canonical_document_id: nil,
        canonical_document_version: %{
          id: Ash.UUID.generate(),
          document_id: id,
          document_type: type
        }
      },
      opts
    )
  end
end
