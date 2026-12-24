# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.PolicyJournalApprovalTest do
  use Backfill.DataCase, async: false

  alias Backfill.{AccountsFixtures, Actor, Tenants, TenantsFixtures}
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Inbound.Finance.InvoiceReactor
  alias Backfill.Ledger.PolicyJournalApproval, as: Approval
  alias Backfill.Money.CurrencyCapability
  alias Backfill.Resources.Finance.{JournalEntry, JournalEntryLine}
  alias Backfill.Resources.PolicyRun
  alias Backfill.Test.{PolicyJournalFixtures, TenantRecords}

  @moduletag sandbox_isolation: "REPEATABLE READ"

  setup do
    tenant =
      TenantsFixtures.tenant_fixture(with_default_chart: true, posting_mode: :require_approval)

    {_, _, _, actor} = AccountsFixtures.user_with_role_fixture(:accountant, %{tenant: tenant})
    payload = PolicyJournalFixtures.payment_payload!(tenant)
    draft = PolicyJournalFixtures.generate!(payload, tenant)
    {:ok, review} = Approval.review(actor, draft.id)
    %{tenant: tenant, actor: actor, payload: payload, draft: draft, review: review}
  end

  test "approval records the reviewer, preserves the policy lines and cannot be replayed", ctx do
    assert {:ok, posted} = approve(ctx)
    assert posted.status == :posted
    assert posted.approval_status == :approved

    assert posted.metadata["policy_approval"] == %{
             "user_id" => ctx.actor.user.id,
             "review_digest" => ctx.review.digest
           }

    assert posted.lineage_key == "policy_run:#{ctx.draft.policy_id}"
    assert posted.canonical_document_version_id == ctx.draft.canonical_document_version_id
    assert Enum.map(posted.lines, & &1.id) == Enum.map(ctx.review.entry.lines, & &1.id)
    assert {:error, :stale_review} = approve(ctx)
    assert TenantRecords.count(ctx.tenant.id, JournalEntry) == 1
    assert TenantRecords.count(ctx.tenant.id, JournalEntryLine) == 2
  end

  test "an all-document requirement blocks a payment missing the dimension", ctx do
    require_region!(ctx, "all")
    draft = PolicyJournalFixtures.payment_draft!(ctx.tenant)
    assert_missing_dimension(ctx, draft)
  end

  test "invoice requirements apply to finance.invoice and can be met on the source", ctx do
    require_region!(ctx, "invoice")

    payload = %{
      "invoice_id" => "invoice-region",
      "issued_at" => ctx.payload["occurred_at"],
      "customer_name" => "Services",
      "total_amount" => "100.00",
      "currency" => "USD",
      "approval_status" => "approved",
      "source_system" => "test",
      "connection_id" => ctx.payload["connection_id"],
      "lines" => [%{"amount" => "100.00", "description" => "Consulting"}]
    }

    draft = PolicyJournalFixtures.generate!(payload, ctx.tenant, InvoiceReactor)
    assert_missing_dimension(ctx, draft)

    corrected = Map.put(payload, "dimensions", %{"region" => "west"})
    replacement = PolicyJournalFixtures.generate!(corrected, ctx.tenant, InvoiceReactor)
    assert entry(ctx, draft.id).status == :superseded
    assert {:ok, review} = Approval.review(ctx.actor, replacement.id)
    assert Enum.all?(review.entry.lines, &(&1.dimensions["region"] == "west"))
    assert {:ok, %{status: :posted}} = Approval.approve(ctx.actor, replacement.id, review.digest)
  end

  test "approves a EUR receipt with a realized USD gain using functional totals", ctx do
    draft = settlement!(ctx, "EUR", "100.00", "1.20")
    assert {:ok, review} = Approval.review(ctx.actor, draft.id)
    assert [cash, ar, gain] = review.entry.lines
    assert cash.transaction_currency == "EUR"
    assert ar.transaction_currency == "EUR"
    assert Decimal.equal?(cash.debit_amount, "100.00")
    assert Decimal.equal?(ar.credit_amount, "100.00")
    assert Decimal.equal?(cash.functional_debit_amount, "120.00")
    assert Decimal.equal?(ar.functional_credit_amount, "110.00")
    assert gain.transaction_currency == "USD"
    assert gain.valuation_basis == :functional_residual
    assert Decimal.equal?(gain.credit_amount, "10.00")
    assert Decimal.equal?(gain.functional_credit_amount, "10.00")

    assert {:ok, posted} = Approval.approve(ctx.actor, draft.id, review.digest)
    assert posted.status == :posted
    assert posted.lines == review.entry.lines
  end

  test "approves a GBP receipt against EUR receivables without a residual", ctx do
    draft = settlement!(ctx, "GBP", "80.00", "1.375")
    assert {:ok, review} = Approval.review(ctx.actor, draft.id)
    assert [cash, ar] = review.entry.lines
    assert cash.transaction_currency == "GBP"
    assert ar.transaction_currency == "EUR"
    assert Decimal.equal?(cash.debit_amount, "80.00")
    assert Decimal.equal?(ar.credit_amount, "100.00")
    assert Decimal.equal?(cash.functional_debit_amount, ar.functional_credit_amount)
    assert {:ok, %{status: :posted}} = Approval.approve(ctx.actor, draft.id, review.digest)
  end

  test "approves an invoice with a separate functional rounding line", ctx do
    tenant = foreign_posting!(ctx.tenant.id, "EUR", "1.50")

    payload = %{
      "invoice_id" => "rounding",
      "issued_at" => ctx.payload["occurred_at"],
      "customer_name" => "Rounding",
      "total_amount" => "0.03",
      "currency" => "EUR",
      "approval_status" => "approved",
      "source_system" => "test",
      "connection_id" => ctx.payload["connection_id"],
      "lines" => [
        %{"amount" => "0.01", "description" => "Service A", "line_type" => "service"},
        %{"amount" => "0.02", "description" => "Service B", "line_type" => "service"}
      ]
    }

    draft = PolicyJournalFixtures.generate!(payload, tenant, InvoiceReactor)
    assert {:ok, review} = Approval.review(ctx.actor, draft.id)
    assert [ar, _, _, rounding] = review.entry.lines
    assert ar.transaction_currency == "EUR"
    assert Decimal.equal?(ar.functional_debit_amount, "0.04")
    assert rounding.valuation_basis == :functional_residual
    assert rounding.transaction_currency == "USD"
    assert Decimal.equal?(rounding.functional_debit_amount, "0.01")
    assert {:ok, %{status: :posted}} = Approval.approve(ctx.actor, draft.id, review.digest)
  end

  test "mixed currencies still require functional balance and valid transaction amounts", ctx do
    draft = settlement!(ctx, "EUR", "100.00", "1.00")
    assert {:ok, review} = Approval.review(ctx.actor, draft.id)
    [cash, _, loss] = review.entry.lines
    assert Decimal.equal?(loss.functional_debit_amount, "10.00")

    modify(ctx, loss, functional_debit_amount: Decimal.new("9.99"))
    assert {:error, :invalid_draft} = Approval.review(ctx.actor, draft.id)
    assert {:error, :invalid_draft} = Approval.approve(ctx.actor, draft.id, review.digest)

    modify(ctx, loss, functional_debit_amount: loss.functional_debit_amount)
    modify(ctx, cash, debit_amount: Decimal.new("0"), transaction_debit_amount: Decimal.new("0"))
    assert {:error, :invalid_draft} = Approval.review(ctx.actor, draft.id)
    modify(ctx, cash, debit_amount: cash.debit_amount)
    assert {:error, :invalid_draft} = Approval.review(ctx.actor, draft.id)
    assert entry(ctx, draft.id).status == :draft
  end

  test "a digest is specific to the active reviewer and company", ctx do
    {_, _, _, outsider} = AccountsFixtures.admin_fixture()
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    {_, _, _, viewer} = AccountsFixtures.user_with_role_fixture(:viewer, %{tenant: ctx.tenant})

    client =
      Actor.for_api_client(ctx.tenant,
        api_client_id: Ecto.UUID.generate(),
        scopes: ["finance:write", "ledger:write"]
      )

    for actor <- [
          nil,
          Actor.system(),
          client,
          viewer,
          %{ctx.actor | impersonator: other.user},
          %{ctx.actor | scopes: ["ledger:write"]}
        ] do
      assert {:error, :forbidden} = Approval.review(actor, ctx.draft.id)
      assert {:error, :forbidden} = Approval.approve(actor, ctx.draft.id, ctx.review.digest)
    end

    assert {:error, :not_found} = Approval.review(outsider, ctx.draft.id)
    assert {:error, :not_found} = Approval.approve(outsider, ctx.draft.id, ctx.review.digest)
    assert {:error, :stale_review} = Approval.approve(other, ctx.draft.id, ctx.review.digest)
    assert {:error, :stale_review} = Approval.approve(ctx.actor, ctx.draft.id, nil)
    assert entry(ctx, ctx.draft.id).status == :draft
  end

  test "manual journal shortcuts cannot post, edit or delete a generated draft", ctx do
    opts = [actor: ctx.actor, tenant: ctx.tenant.id, authorize?: true]
    assert {:error, _} = Ledger.post_journal_entry(ctx.draft, opts)
    assert {:error, _} = Ledger.update_draft_journal_entry(ctx.draft, %{memo: "new"}, opts)
    assert {:error, _} = Ledger.update_journal_entry_memo(ctx.draft, %{memo: "new"}, opts)
    assert {:error, _} = Ledger.delete_journal_entry(ctx.draft, opts)
    assert {:error, _} = Ash.update(ctx.draft, %{}, Keyword.put(opts, :action, :approve_policy))
    assert entry(ctx, ctx.draft.id).status == :draft
    assert TenantRecords.count(ctx.tenant.id, JournalEntryLine) == 2
  end

  test "a line-only change invalidates the review and unbalanced drafts cannot be approved",
       ctx do
    [first | _] = ctx.review.entry.lines
    modify(ctx, first, memo: "changed during review")
    assert {:error, :stale_review} = approve(ctx)
    assert {:ok, revised} = Approval.review(ctx.actor, ctx.draft.id)
    refute revised.digest == ctx.review.digest

    modify(ctx, first,
      debit_amount: Decimal.new("50"),
      transaction_debit_amount: Decimal.new("50")
    )

    assert {:error, :invalid_draft} = Approval.review(ctx.actor, ctx.draft.id)
    assert {:error, :invalid_draft} = Approval.approve(ctx.actor, ctx.draft.id, revised.digest)
    assert entry(ctx, ctx.draft.id).status == :draft
  end

  test "a newer source version blocks posting before its policy worker runs", ctx do
    assert {:ok, _} =
             Reactor.run(
               Backfill.Inbound.Finance.PaymentReactor,
               %{tenant: ctx.tenant, payload: %{ctx.payload | "amount" => "80.00"}}
             )

    assert {:error, :stale_review} = approve(ctx)
    assert entry(ctx, ctx.draft.id).status == :draft
  end

  test "a correction and its exact reversal require one approval even after more revisions",
       ctx do
    assert {:ok, original} = approve(ctx)
    obsolete = generate(ctx, "90.00")
    assert {:ok, old} = Approval.review(ctx.actor, obsolete.id)
    latest = generate(ctx, "95.00")
    assert {:error, :stale_review} = Approval.approve(ctx.actor, old.reversal.id, old.digest)
    assert {:ok, pair} = Approval.review(ctx.actor, latest.id)
    assert pair.original.id == original.id
    assert pair.reversal.reverses_entry_id == original.id
    assert {:ok, from_reversal} = Approval.review(ctx.actor, pair.reversal.id)
    assert from_reversal.digest == pair.digest
    assert {:ok, posted} = Approval.approve(ctx.actor, pair.reversal.id, pair.digest)
    assert posted.id == latest.id
    assert posted.status == :posted
    assert entry(ctx, obsolete.id).status == :superseded
    assert entry(ctx, old.reversal.id).status == :superseded
    assert entry(ctx, original.id).status == :reversed
    reversal = entry(ctx, pair.reversal.id)
    assert reversal.status == :posted
    assert reversal.metadata["policy_approval"] == posted.metadata["policy_approval"]
    run = TenantRecords.get!(ctx.tenant.id, PolicyRun, original.policy_id)
    assert run.status == :reversed
    assert run.reversal_entry_id == reversal.id
    assert {:error, :stale_review} = Approval.approve(ctx.actor, latest.id, pair.digest)
  end

  test "a closed replacement rolls back the entire correction, including the original run", ctx do
    assert {:ok, original} = approve(ctx)

    earlier =
      PolicyJournalFixtures.generate!(
        %{ctx.payload | "amount" => "95.00", "occurred_at" => "2026-01-10T12:00:00Z"},
        ctx.tenant
      )

    assert {:ok, pair} = Approval.review(ctx.actor, earlier.id)
    assert pair.reversal.entry_date == ~D[2026-01-15]
    assert earlier.entry_date == ~D[2026-01-10]

    {:ok, _} =
      Tenants.set_closing_date(ctx.tenant, %{
        books_closed_through: earlier.entry_date,
        closing_date_enforcement: :hard_block
      })

    assert {:error, :period_closed} = Approval.approve(ctx.actor, earlier.id, pair.digest)
    assert entry(ctx, original.id).status == :pending_reversal
    assert entry(ctx, earlier.id).status == :draft
    assert entry(ctx, pair.reversal.id).status == :draft
    refute entry(ctx, pair.reversal.id).metadata["policy_approval"]

    assert TenantRecords.get!(ctx.tenant.id, PolicyRun, original.policy_id).status ==
             :pending_reversal
  end

  test "a balanced reversal must also offset the original reporting dimensions", ctx do
    assert {:ok, _} = approve(ctx)
    replacement = generate(ctx, "90.00")
    assert {:ok, pair} = Approval.review(ctx.actor, replacement.id)
    modify(ctx, hd(pair.reversal.lines), dimensions: %{"project" => "different"})

    assert {:error, :invalid_draft} = Approval.review(ctx.actor, replacement.id)
    assert {:error, :invalid_draft} = Approval.approve(ctx.actor, pair.reversal.id, pair.digest)
    assert entry(ctx, replacement.id).status == :draft
    assert entry(ctx, pair.reversal.id).status == :draft
  end

  test "an orphaned correction cannot be split or posted alone", ctx do
    assert {:ok, _} = approve(ctx)
    replacement = generate(ctx, "90.00")
    assert {:ok, pair} = Approval.review(ctx.actor, replacement.id)
    modify(ctx, pair.reversal, approval_set_id: nil)
    assert {:error, :invalid_draft} = Approval.approve(ctx.actor, replacement.id, pair.digest)
    assert {:error, :invalid_draft} = Approval.review(ctx.actor, pair.reversal.id)
    modify(ctx, replacement, approval_set_id: nil)
    assert {:error, :invalid_draft} = Approval.review(ctx.actor, replacement.id)
    assert entry(ctx, replacement.id).status == :draft
    assert entry(ctx, pair.reversal.id).status == :draft
  end

  defp require_region!(ctx, scope) do
    Ledger.create_dimension_definition!(
      %{tenant_id: ctx.tenant.id, key: "region", label: "Region", required_scopes: [scope]},
      tenant: ctx.tenant.id,
      authorize?: false
    )
  end

  defp assert_missing_dimension(ctx, draft) do
    assert {:error, :invalid_dimensions} = Approval.review(ctx.actor, draft.id)

    assert {:error, :invalid_dimensions} =
             Approval.approve(ctx.actor, draft.id, ctx.review.digest)

    assert entry(ctx, draft.id).status == :draft
  end

  defp foreign_posting!(tenant_id, currency, rate) do
    {:ok, _} = CurrencyCapability.transition(tenant_id, :foreign_documents)
    {:ok, tenant} = CurrencyCapability.transition(tenant_id, :foreign_posting)

    Finance.create_exchange_rate!(
      %{
        tenant_id: tenant.id,
        rate_date: ~D[2026-01-15],
        from_currency: currency,
        to_currency: "USD",
        rate: Decimal.new(rate),
        source: "manual",
        source_reference: "settlement-#{currency}",
        observed_at: DateTime.utc_now()
      },
      authorize?: false,
      tenant: tenant.id
    )

    tenant
  end

  # Settle a EUR 100 invoice originally carried at USD 110.
  defp settlement!(ctx, currency, amount, rate) do
    tenant = foreign_posting!(ctx.tenant.id, currency, rate)

    allocation = %{
      "invoice_id" => "invoice-eur",
      "amount" => "100.00",
      "document_currency" => "EUR",
      "document_amount" => "100.00",
      "settlement_currency" => currency,
      "settlement_amount" => amount,
      "original_document_amount" => "100.00",
      "original_functional_carrying_amount" => "110.00",
      "historical_rate" => "1.10",
      "historical_rate_date" => "2026-01-10",
      "historical_rate_source" => "original_document_posting",
      "final_allocation" => true
    }

    ctx.payload
    |> Map.merge(%{
      "payment_id" => Ecto.UUID.generate(),
      "currency" => currency,
      "amount" => amount,
      "allocations" => [allocation]
    })
    |> PolicyJournalFixtures.generate!(tenant)
  end

  defp generate(ctx, amount),
    do: PolicyJournalFixtures.generate!(%{ctx.payload | "amount" => amount}, ctx.tenant)

  defp entry(ctx, id), do: TenantRecords.get!(ctx.tenant.id, JournalEntry, id)
  defp approve(ctx), do: Approval.approve(ctx.actor, ctx.draft.id, ctx.review.digest)

  defp modify(ctx, record, changes) do
    Repo.with_tenant(ctx.tenant.id, fn ->
      query =
        from(r in record.__struct__, where: r.id == ^record.id and r.tenant_id == ^ctx.tenant.id)

      assert {1, _} = Repo.update_all(query, set: changes)
    end)
  end
end
