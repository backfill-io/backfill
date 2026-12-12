# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Platform.TotalsRollupBackfillConcurrencyTest do
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Backfill.Test.LockContention, only: [blocked_task: 1]
  import Ecto.Query

  alias Backfill.Documents.{LinesPersistence, Versioning}
  alias Backfill.FinanceFixtures
  alias Backfill.Platform.TotalsRollupBackfill
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalVersion, DocumentLine}
  alias Backfill.Resources.Finance.{Expense, JournalEntry, SalesReceipt}
  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.{AuditLogWorker, RunPoliciesWorker}
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :production_shaped

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    tenant = TenantsFixtures.tenant_fixture()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> TenantsFixtures.delete_committed_tenant!(tenant.id) end)
    end)

    %{tenant_id: tenant.id}
  end

  test "a committed edit wins over scanned totals and the next page reads fresh data", %{
    tenant_id: tenant_id
  } do
    [first, second] = Enum.sort_by([expense!(tenant_id), expense!(tenant_id)], & &1.id)

    Repo.with_tenant(tenant_id, fn -> edit!(first, total_amount: nil) end)

    # The scan sees 108 for the first row until this transaction commits.
    # The second page should be read after the first candidate is processed.
    task =
      Repo.with_tenant(tenant_id, fn ->
        Repo.document_version_xact_lock(tenant_id, first.id)
        edit!(first, amount: Decimal.new("158.00"), total_amount: Decimal.new("158.00"))
        edit!(second, amount: Decimal.new("208.00"), total_amount: Decimal.new("208.00"))
        blocked_task(fn -> apply_backfill(tenant_id, batch_size: 1) end)
      end)

    result = Task.await(task, 10_000)
    current = TenantRecords.get!(tenant_id, Expense, first.id)
    assert Decimal.equal?(current.amount, 158)
    assert current.total_amount == Decimal.new("158.00")
    assert is_nil(current.subtotal)
    assert is_nil(current.discount_amount)

    assert [%{status: :blocked, reason: :document_changed} = skipped, %{status: :applied}] =
             result.rows

    assert skipped.document_id == first.id
    assert Decimal.equal?(skipped.resource_totals.total, 158)
    assert is_nil(skipped.backfill_totals)
    assert Decimal.equal?(TenantRecords.get!(tenant_id, Expense, second.id).subtotal, 200)
    assert result.counts["scanned"] == 2
    assert result.counts["blocked"] == 1
    assert result.counts["applied"] == 1
    assert result.counts["failed"] == 0
    assert result.counts["candidates"] == 0
    assert_audit(result)

    assert_enqueued(
      worker: AuditLogWorker,
      args: %{action: "expense.backfill_rollups", resource_id: second.id}
    )

    refute_enqueued(
      worker: AuditLogWorker,
      args: %{action: "expense.backfill_rollups", resource_id: first.id}
    )

    assert TenantRecords.count(tenant_id, CanonicalVersion) == 0
    assert_no_posting(tenant_id)

    retry = apply_backfill(tenant_id)
    assert retry.counts["applied"] == 1
    assert retry.counts["noop"] == 1
    assert Decimal.equal?(TenantRecords.get!(tenant_id, Expense, first.id).subtotal, 150)
  end

  test "overlapping limited runs write once and both defer the next candidate", %{
    tenant_id: tenant_id
  } do
    [first, second] = Enum.sort_by([expense!(tenant_id), expense!(tenant_id)], & &1.id)

    tasks =
      Repo.with_tenant(tenant_id, fn ->
        Repo.document_version_xact_lock(tenant_id, first.id)

        for _ <- 1..2 do
          blocked_task(fn -> apply_backfill(tenant_id, limit: 1) end)
        end
      end)

    results = Task.await_many(tasks, 10_000)
    assert Enum.sort(Enum.map(results, & &1.counts["applied"])) == [0, 1]
    assert Enum.sort(Enum.map(results, & &1.counts["noop"])) == [0, 1]

    for result <- results do
      assert result.counts["deferred"] == 1
      assert result.counts["scanned"] == 2
      assert_audit(result)
    end

    assert Decimal.equal?(TenantRecords.get!(tenant_id, Expense, first.id).subtotal, 100)
    assert is_nil(TenantRecords.get!(tenant_id, Expense, second.id).subtotal)

    assert [_] =
             all_enqueued(
               worker: AuditLogWorker,
               args: %{action: "expense.backfill_rollups", resource_id: first.id}
             )

    assert_no_posting(tenant_id)
  end

  test "a first version and a replacement with identical totals invalidate scanned candidates", %{
    tenant_id: tenant_id
  } do
    [first, second] = Enum.sort_by([expense!(tenant_id), expense!(tenant_id)], & &1.id)
    previous = version!(second, "before")

    {task, initial, replacement} =
      Repo.with_tenant(tenant_id, fn ->
        Repo.document_version_xact_lock(tenant_id, first.id)
        task = blocked_task(fn -> apply_backfill(tenant_id, batch_size: 2) end)
        {task, version!(first, "initial"), version!(second, "after")}
      end)

    result = Task.await(task, 10_000)
    assert result.counts["legacy_payload_rows"] == 1
    assert result.counts["blocked"] == 2
    assert result.counts["applied"] == 0
    assert result.counts["failed"] == 0

    for row <- result.rows do
      assert row.status == :blocked
      assert row.reason == :canonical_version_changed
      assert row.classification == :match
      assert is_nil(row.replacement_source)
      assert is_nil(TenantRecords.get!(tenant_id, Expense, row.document_id).subtotal)
    end

    assert TenantRecords.count(tenant_id, CanonicalVersion) == 3
    refute TenantRecords.get!(tenant_id, CanonicalVersion, previous.id).latest
    assert TenantRecords.get!(tenant_id, CanonicalVersion, initial.id).latest
    assert TenantRecords.get!(tenant_id, CanonicalVersion, replacement.id).latest
    assert_audit(result)
    assert_no_posting(tenant_id)
  end

  test "an amount-only edit is detected even with an unchanged total and timestamp", %{
    tenant_id: tenant_id
  } do
    expense = expense!(tenant_id)

    result = run_during_edit(expense, amount: Decimal.new("158.00"))

    assert [%{status: :blocked, reason: :document_changed}] = result.rows
    current = TenantRecords.get!(tenant_id, Expense, expense.id)
    assert current.updated_at == expense.updated_at
    assert Decimal.equal?(current.amount, 158)
    assert Decimal.equal?(current.total_amount, 108)
    assert is_nil(current.subtotal)
    assert_audit(result)
  end

  test "concurrently populated rollups become a noop, even when they differ from the scan", %{
    tenant_id: tenant_id
  } do
    expense = expense!(tenant_id)

    result =
      run_during_edit(expense, subtotal: Decimal.new("105"), discount_amount: Decimal.new("5"))

    assert [%{status: :noop, reason: :rollups_already_populated}] = result.rows
    assert result.counts["applied"] == 0
    assert result.counts["noop"] == 1
    current = TenantRecords.get!(tenant_id, Expense, expense.id)
    assert Decimal.equal?(current.subtotal, 105)
    assert Decimal.equal?(current.discount_amount, 5)
    assert_audit(result)
  end

  test "a writer holding only the document row can proceed without lock inversion", %{
    tenant_id: tenant_id
  } do
    expense = expense!(tenant_id)

    result =
      Repo.with_tenant(tenant_id, fn ->
        edit!(expense, tax_amount: Decimal.new("10"))

        Task.async(fn -> Sandbox.unboxed_run(Repo, fn -> apply_backfill(tenant_id) end) end)
        |> Task.await(5_000)
      end)

    assert [%{status: :blocked, reason: :document_busy}] = result.rows
    assert result.counts["applied"] == 0
    assert result.counts["blocked"] == 1
    assert is_nil(TenantRecords.get!(tenant_id, Expense, expense.id).subtotal)
    assert_audit(result)
  end

  test "sales receipt lines are rechecked under lock for the version that supplied the totals", %{
    tenant_id: tenant_id
  } do
    receipt =
      FinanceFixtures.create_sales_receipt!(
        %{
          tenant_id: tenant_id,
          source_id: Ecto.UUID.generate(),
          amount: Decimal.new("108.00"),
          total_amount: Decimal.new("108.00"),
          receipt_date: ~D[2026-04-20]
        },
        tenant: tenant_id
      )

    version = version!(receipt, "receipt", "finance.sales_receipt")

    lines = [
      %{"line_type" => "service", "amount" => "100"},
      %{"line_type" => "tax", "amount" => "8"}
    ]

    assert {:ok, _} =
             LinesPersistence.persist_lines(tenant_id, receipt.id, version.id, lines,
               authorize?: false
             )

    task =
      Repo.with_tenant(tenant_id, fn ->
        Repo.document_version_xact_lock(tenant_id, receipt.id)

        task =
          blocked_task(fn ->
            TotalsRollupBackfill.run(tenant_id, apply: true, document_types: [:sales_receipt])
          end)

        {1, nil} =
          Repo.update_all(
            from(l in DocumentLine,
              where:
                l.tenant_id == ^tenant_id and l.version_id == ^version.id and
                  l.line_type == "service"
            ),
            set: [amount: Decimal.new("120")]
          )

        task
      end)

    result = Task.await(task, 10_000)

    assert [%{status: :blocked, classification: :mismatch, reason: :document_changed}] =
             result.rows

    assert is_nil(TenantRecords.get!(tenant_id, SalesReceipt, receipt.id).subtotal)
    assert TenantRecords.count(tenant_id, CanonicalVersion) == 1
    assert_audit(result)
    assert_no_posting(tenant_id)
  end

  defp run_during_edit(expense, attrs) do
    Repo.with_tenant(expense.tenant_id, fn ->
      Repo.document_version_xact_lock(expense.tenant_id, expense.id)
      task = blocked_task(fn -> apply_backfill(expense.tenant_id) end)
      edit!(expense, attrs)
      task
    end)
    |> Task.await(10_000)
  end

  defp version!(document, note, type \\ "finance.expense") do
    payload = %{
      "note" => note,
      "amount" => "108.00",
      "totals" => %{
        "subtotal" => "100.00",
        "tax" => "8.00",
        "discounts" => "0.00",
        "total" => "108.00"
      }
    }

    {:ok, version} =
      Versioning.create_version(document, type, document.tenant_id, payload_map: payload)

    version
  end

  defp expense!(tenant_id) do
    FinanceFixtures.create_expense!(
      %{
        tenant_id: tenant_id,
        source_id: Ecto.UUID.generate(),
        amount: Decimal.new("108.00"),
        tax_amount: Decimal.new("8.00"),
        expense_date: ~D[2026-04-20]
      },
      tenant: tenant_id
    )
  end

  defp edit!(expense, attrs) do
    {1, nil} =
      Repo.update_all(
        from(e in Expense, where: e.tenant_id == ^expense.tenant_id and e.id == ^expense.id),
        set: attrs
      )
  end

  defp apply_backfill(tenant_id, opts \\ []) do
    TotalsRollupBackfill.run(tenant_id, [apply: true, document_types: [:expense]] ++ opts)
  end

  defp assert_audit(result) do
    assert_enqueued(
      worker: AuditLogWorker,
      args: %{
        tenant_id: result.tenant_id,
        action: "totals_rollup_backfill.run",
        metadata: %{counts: result.counts}
      }
    )
  end

  defp assert_no_posting(tenant_id) do
    assert TenantRecords.count(tenant_id, JournalEntry) == 0
    refute_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: tenant_id})
  end
end
