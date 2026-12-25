# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.PreviewTest do
  use Backfill.DataCase, async: false

  alias Backfill.{AccountsFixtures, Actor, FinancialProposals, Tenants, TenantsFixtures}
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.FinancialProposals.Preview
  alias Backfill.Resources.Finance.{BankAccount, BankTransaction, Proposal}

  @moduletag sandbox_isolation: "REPEATABLE READ", tmp_dir: true

  setup %{tmp_dir: dir} do
    for {key, value} <- [storage_backend: :local, local_storage_path: dir] do
      old = Application.fetch_env(:backfill_core, key)
      Application.put_env(:backfill_core, key, value)

      on_exit(fn ->
        case old do
          {:ok, old} -> Application.put_env(:backfill_core, key, old)
          :error -> Application.delete_env(:backfill_core, key)
        end
      end)
    end

    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {_, _, _, actor} = AccountsFixtures.member_fixture(%{tenant: tenant})
    opts = FinancialProposals.opts(actor)

    chart =
      Map.new(~w(ar bank shipping_income expense), fn key ->
        [account] = Ledger.get_account_by_slot!(key, opts)
        {key, account.id}
      end)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{"source_system" => "manual", "source_id" => "customer", "name" => "Studio"}
        },
        opts
      )

    client =
      Actor.for_api_client(tenant,
        api_client_id: Ecto.UUID.generate(),
        scopes: ["proposals:write"]
      )

    %{
      actor: actor,
      tenant: tenant,
      opts: opts,
      chart: chart,
      customer: customer.id,
      client: client
    }
  end

  test "forecast uses the selected GL accounts without creating documents, then survives importing the reviewed parent",
       ctx do
    invoice = invoice(ctx)
    receipt = payment(ctx, invoice)
    assert {:ok, preview} = Preview.build(ctx.actor, [invoice, receipt])
    assert preview.ready?, inspect(preview.items)
    assert {:ok, ^preview} = Preview.build(ctx.actor, [invoice, receipt])
    [issued, paid] = preview.items

    assert Enum.map(issued.lines, & &1.account_id) == [
             ctx.chart["ar"],
             ctx.chart["shipping_income"]
           ]

    assert Enum.map(paid.lines, & &1.account_id) == [ctx.chart["bank"], ctx.chart["ar"]]

    assert Enum.all?(
             paid.lines ++ issued.lines,
             &(is_binary(&1.account_name) and &1.account_name != "")
           )

    assert %{
             :functional_currency_balance => :passed,
             :accounting_equation => :passed,
             :determinism => :passed
           } = paid.checks

    [total] = preview.totals
    assert Decimal.equal?(total.debits, "140")
    assert Decimal.equal?(total.credits, "140")
    assert Decimal.equal?(total.assets, "100")
    assert Decimal.equal?(total.net_income, "100")
    assert Finance.list_canonical_invoices!(ctx.opts) == []
    assert Finance.list_canonical_payments!(ctx.opts) == []
    assert Ledger.list_journal_entries!(ctx.opts) == []

    assert {:ok, %{ready?: false, items: [only]}} = Preview.build(ctx.actor, [receipt])
    assert only.blockers == [:invoice_not_selected]
    assert only.fingerprint == paid.fingerprint
    assert {:ok, imported} = FinancialProposals.approve(ctx.actor, invoice.id, invoice.digest)
    assert {:ok, %{ready?: true, items: [after_import]}} = Preview.build(ctx.actor, [receipt])
    assert after_import.fingerprint == paid.fingerprint

    deposit =
      bank_item(ctx, :bank_deposit, "100.00", %{
        "invoice_id" => imported.result["document_id"],
        "deposit_to_account_id" => ctx.chart["bank"],
        "customer_id" => ctx.customer
      })

    assert {:ok, %{ready?: false, items: [one, two]}} =
             Preview.build(ctx.actor, [receipt, deposit])

    assert one.blockers == [:conflicting_selection]
    assert two.blockers == [:conflicting_selection]
  end

  test "a receipt with a stale customer name blocks preview before and after import", ctx do
    invoice = invoice(ctx)
    receipt = payment(ctx, invoice)
    stale = %{receipt | result: Map.put(receipt.result, "customer_name", "Former name")}

    assert {:ok, %{ready?: false, items: [_, %{blockers: [:stale_invoice_dependency]}]}} =
             Preview.build(ctx.actor, [invoice, stale])

    assert {:ok, _} = FinancialProposals.approve(ctx.actor, invoice.id, invoice.digest)

    assert {:ok, %{ready?: false, items: [%{blockers: [:stale_invoice_dependency]}]}} =
             Preview.build(ctx.actor, [stale])
  end

  test "a matching bank credit holds a screenshot-backed receipt", ctx do
    invoice = invoice(ctx)
    receipt = payment(ctx, invoice)
    assert {:ok, %{ready?: true}} = Preview.build(ctx.actor, [invoice, receipt])
    bank_item(ctx, :bank_deposit, "40.00", %{}, ~U[2026-09-10 12:00:00Z])

    assert {:ok, %{ready?: false, items: [_, held]}} =
             Preview.build(ctx.actor, [invoice, receipt])

    assert held.blockers == [:matching_bank_credit]
    assert {:ok, _} = FinancialProposals.approve(ctx.actor, invoice.id, invoice.digest)

    assert {:error, :matching_bank_credit} =
             FinancialProposals.approve(ctx.actor, receipt.id, receipt.digest)

    assert Finance.list_canonical_payments!(ctx.opts) == []
  end

  test "company invoice approval prevents an automatic dependent receipt", ctx do
    {_, _, _, admin} = AccountsFixtures.admin_fixture(%{tenant: ctx.tenant})
    invoice = invoice(ctx)
    receipt = payment(ctx, invoice)
    assert {:ok, %{items: [before, _]}} = Preview.build(ctx.actor, [invoice, receipt])

    assert {:ok, _} =
             Tenants.update_tenant(
               ctx.tenant,
               %{approval_settings: %{"invoice" => true}},
               FinancialProposals.opts(admin)
             )

    assert {:ok, %{ready?: false, items: [issued, paid]}} =
             Preview.build(ctx.actor, [invoice, receipt])

    assert :invoice_approval_required in issued.warnings
    assert :invoice_approval_required in paid.blockers
    refute issued.fingerprint == before.fingerprint
  end

  test "both receipt types warn about journal review when invoices are exempt", ctx do
    {_, _, _, admin} = AccountsFixtures.admin_fixture(%{tenant: ctx.tenant})
    invoice = invoice(ctx)
    receipt = payment(ctx, invoice)

    deposit =
      bank_item(ctx, :bank_deposit, "100.00", %{
        "invoice_proposal_id" => invoice.id,
        "deposit_to_account_id" => ctx.chart["bank"],
        "customer_id" => ctx.customer
      })

    receipts = [receipt, deposit]

    previews =
      for item <- receipts do
        assert {:ok, %{ready?: true, items: [_, auto]}} =
                 Preview.build(ctx.actor, [invoice, item])

        assert auto.warnings == []
        auto
      end

    assert {:ok, _} =
             Tenants.update_tenant(
               ctx.tenant,
               %{posting_mode: :require_approval, approval_settings: %{"invoice" => false}},
               FinancialProposals.opts(admin)
             )

    for {item, auto} <- Enum.zip(receipts, previews) do
      assert {:ok, %{ready?: true, items: [issued, pending]}} =
               Preview.build(ctx.actor, [invoice, item])

      assert issued.warnings == []
      assert pending.warnings == [:journal_approval_required]
      assert pending.lines == auto.lines
      refute pending.fingerprint == auto.fingerprint
    end
  end

  test "LedgerCI rejects an unbalanced journal and a closed posting period", ctx do
    draft = journal(ctx, "12.34")
    assert {:ok, %{ready?: true, items: [item]}} = Preview.build(ctx.actor, [draft])
    assert item.debits == "12.34"

    assert {:ok, %{ready?: false, items: [bad]}} =
             Preview.build(ctx.actor, [journal(ctx, "12.35")])

    assert :functional_currency_balance in bad.blockers
    assert :accounting_equation in bad.blockers

    assert {:ok, _} =
             Tenants.set_closing_date(ctx.tenant, %{
               books_closed_through: ~D[2026-09-30],
               closing_date_enforcement: :hard_block
             })

    assert {:ok, %{ready?: false, items: [closed]}} = Preview.build(ctx.actor, [draft])
    assert :closed_periods in closed.blockers
  end

  test "client, duplicate selections, stale revisions and foreign books are refused", ctx do
    entry = journal(ctx, "12.34")
    assert {:error, _} = Preview.build(ctx.client, [entry])
    assert {:error, _} = Preview.build(ctx.actor, [entry, entry])
    assert {:error, _} = Preview.build(ctx.actor, [%{entry | tenant_id: Ecto.UUID.generate()}])
    assert {:error, _} = Preview.build(ctx.actor, [%{entry | digest: "stale"}])

    assert {:ok, %{ready?: false, items: [%{blockers: [:unsupported_proposal]}]}} =
             Preview.build(ctx.actor, [%{entry | kind: :invoice_extraction}])
  end

  test "a linked bank deposit projects a single receipt and a category has no GL effect", ctx do
    invoice = invoice(ctx)

    deposit =
      bank_item(ctx, :bank_deposit, "100.00", %{
        "invoice_proposal_id" => invoice.id,
        "deposit_to_account_id" => ctx.chart["bank"],
        "customer_id" => ctx.customer
      })

    category =
      bank_item(ctx, :bank_category, "-30.05", %{"expense_account_id" => ctx.chart["expense"]})

    assert {:ok, preview} = Preview.build(ctx.actor, [invoice, deposit, category])
    assert preview.ready?, inspect(preview.items)
    [_, paid, categorized] = preview.items
    assert Decimal.equal?(paid.debits, "100")
    assert categorized.lines == []
    assert :category_only in categorized.warnings
    assert Decimal.equal?(hd(preview.totals).debits, "200")

    repeated = %{category | id: Ecto.UUID.generate()}

    assert {:ok, %{ready?: false, items: [first, second]}} =
             Preview.build(ctx.actor, [category, repeated])

    assert first.blockers == [:conflicting_selection]
    assert second.blockers == [:conflicting_selection]

    stale = proposal(ctx, :bank_category, %{category.payload | "amount" => "-30.06"})

    assert {:ok, %{items: [%{blockers: [:bank_transaction_changed]}]}} =
             Preview.build(ctx.actor, [stale])

    assert {:ok, %{items: [_, first, second]}} =
             Preview.build(ctx.actor, [invoice, deposit, payment(ctx, invoice)])

    assert :conflicting_selection in first.blockers
    assert :conflicting_selection in second.blockers
  end

  defp invoice(ctx) do
    submit(
      ctx,
      "import_invoice",
      %{
        "document_number" => "INV-123",
        "document_date" => "2026-09-01",
        "due_date" => "2026-09-30",
        "customer_id" => ctx.customer,
        "currency" => "USD",
        "total_amount" => "100.00",
        "lines" => [
          %{
            "description" => "Freight",
            "account_id" => ctx.chart["shipping_income"],
            "amount" => "100.00"
          }
        ]
      },
      "issued.pdf",
      "application/pdf",
      "%PDF-1.7\nInvoice\n%%EOF"
    )
  end

  defp payment(ctx, invoice) do
    submit(
      ctx,
      "record_payment",
      %{
        "invoice_proposal_id" => invoice.id,
        "deposit_account_id" => ctx.chart["bank"],
        "payment_date" => "2026-09-10",
        "currency" => "USD",
        "amount" => "40.00"
      },
      "receipt.jpg",
      "image/jpeg",
      <<255, 216, 255, "Deposit">>
    )
  end

  defp submit(ctx, action, payload, file, type, bytes) do
    evidence = %{
      "filename" => file,
      "content_type" => type,
      "base64_content" => Base.encode64(bytes)
    }

    request = %{"action" => action, "payload" => payload, "evidence" => [evidence]}

    assert {:ok, %{"id" => id}} =
             FinancialProposals.submit_external(ctx.client, request, Ecto.UUID.generate())

    Finance.get_proposal!(id, ctx.opts)
  end

  defp journal(ctx, credit) do
    proposal(ctx, :journal_entry, %{
      "currency" => "USD",
      "entry_date" => "2026-09-03",
      "memo" => "Manual",
      "lines" => [
        %{"account_id" => ctx.chart["expense"], "debit_amount" => "12.34"},
        %{"account_id" => ctx.chart["bank"], "credit_amount" => credit}
      ]
    })
  end

  defp bank_item(ctx, kind, amount, attrs, posted_at \\ ~U[2026-09-13 12:00:00Z]) do
    tenant_id = ctx.tenant.id

    bank =
      Ash.create!(
        BankAccount,
        %{
          tenant_id: tenant_id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          name: "Checking",
          institution_name: "Test Bank",
          account_type: "checking",
          currency: "USD",
          gl_account_id: ctx.chart["bank"]
        },
        tenant: tenant_id,
        authorize?: false
      )

    txn =
      Ash.create!(
        BankTransaction,
        %{
          tenant_id: tenant_id,
          bank_account_id: bank.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          amount: Decimal.new(amount),
          currency: "USD",
          posted_at: posted_at,
          transaction_type: "other",
          status: "pending"
        },
        tenant: tenant_id,
        authorize?: false
      )

    proposal(
      ctx,
      kind,
      Map.merge(attrs, %{
        "bank_account_id" => bank.id,
        "bank_transaction_id" => txn.id,
        "posted_at" => DateTime.to_iso8601(txn.posted_at),
        "amount" => amount,
        "currency" => "USD"
      })
    )
  end

  defp proposal(ctx, kind, payload) do
    %Proposal{
      id: Ecto.UUID.generate(),
      tenant_id: ctx.tenant.id,
      api_client_id: ctx.client.api_client_id,
      origin: :api,
      status: :draft,
      kind: kind,
      payload: payload,
      result: %{},
      digest: FinancialProposals.digest(payload)
    }
  end
end
