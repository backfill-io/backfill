# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Platform.TotalsRollupBackfillTest do
  use Backfill.DataCase, async: false

  import Backfill.FinanceFixtures
  import Ecto.Query

  alias Backfill.Platform.{TotalsReconciliation, TotalsRollupBackfill}
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{Expense, Invoice, SalesReceipt}
  alias Backfill.TenantsFixtures

  test "dry run surfaces invoice and sales receipt candidates" do
    tenant = TenantsFixtures.tenant_fixture()

    invoice = create_invoice_candidate!(tenant.id, "inv-rollup-candidate")
    sales_receipt = create_sales_receipt_candidate!(tenant.id, "sr-rollup-candidate")

    result = TotalsRollupBackfill.run(tenant.id)

    assert result.counts["scanned"] == 2
    assert result.counts["candidates"] == 2
    assert result.counts["blocked"] == 0

    invoice_row = Enum.find(result.rows, &(&1.document_id == invoice.id))
    assert invoice_row.status == :candidate
    assert invoice_row.replacement_source == :calculation
    assert invoice_row.backfill_totals.subtotal == Decimal.new("100.00")
    assert invoice_row.backfill_totals.tax == Decimal.new("10.00")
    assert invoice_row.backfill_totals.discounts == Decimal.new("5.00")

    sales_receipt_row = Enum.find(result.rows, &(&1.document_id == sales_receipt.id))
    assert sales_receipt_row.status == :candidate
    assert sales_receipt_row.replacement_source == :calculation
  end

  test "keeps report rows, order and counts across full and partial pages" do
    tenant = TenantsFixtures.tenant_fixture()
    invoices = for n <- 1..5, do: create_invoice_candidate!(tenant.id, "inv-page-#{n}")
    receipt = create_sales_receipt_candidate!(tenant.id, "receipt-page")
    opts = [document_types: [:invoice, :sales_receipt], classified_at: DateTime.utc_now()]
    report = TotalsReconciliation.report(tenant.id, opts)

    assert report.counts.match == 6
    assert report.counts.total == 6
    ids = Enum.sort(Enum.map(invoices, & &1.id)) ++ [receipt.id]
    assert Enum.map(report.rows, & &1.document_id) == ids
    assert TotalsReconciliation.report(tenant.id, [batch_size: 2] ++ opts) == report
    assert TotalsReconciliation.report(tenant.id, [batch_size: 1] ++ opts) == report
  end

  test "a dry run reads invoice versions once per page without loading lines" do
    tenant = TenantsFixtures.tenant_fixture()
    for n <- 1..5, do: create_invoice_candidate!(tenant.id, "inv-batch-#{n}")

    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, [:backfill, :repo, :query], &__MODULE__.read_batch/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    report = TotalsRollupBackfill.run(tenant.id, document_types: [:invoice], batch_size: 2)
    assert report.counts["candidates"] == 5
    assert_received {:versions_read, 2}
    assert_received {:versions_read, 2}
    assert_received {:versions_read, 1}
    refute_received {:versions_read, _}
    refute_received :lines_read
  end

  def read_batch(_, _, %{query: "SELECT" <> sql, result: {:ok, %{num_rows: rows}}}, pid)
      when pid == self() do
    cond do
      String.contains?(sql, "canonical_versions") -> send(pid, {:versions_read, rows})
      String.contains?(sql, "document_lines") -> send(pid, :lines_read)
      true -> :ok
    end
  end

  def read_batch(_, _, _, _), do: :ok

  test "limit is global across pages and document types, skipping blocked and populated rows" do
    tenant = TenantsFixtures.tenant_fixture()

    blocked =
      create_invoice_candidate!(tenant.id, "inv-blocked", payload: suspicious_invoice_payload())

    expenses = for n <- 1..3, do: create_expense_candidate!(tenant.id, "exp-page-#{n}")
    receipt = create_sales_receipt_candidate!(tenant.id, "sr-page")
    opts = [document_types: [:invoice, :expense, :sales_receipt], batch_size: 1]

    dry_run = TotalsRollupBackfill.run(tenant.id, [limit: 0] ++ opts)
    assert dry_run.counts["deferred"] == 4
    assert dry_run.counts["candidates"] == 0
    assert dry_run.counts["blocked"] == 1

    first = TotalsRollupBackfill.run(tenant.id, [apply: true, limit: 2] ++ opts)
    assert first.counts["scanned"] == 5
    assert first.counts["legacy_payload_rows"] == 2

    assert first.counts["by_document_type"] == %{
             "expense" => 3,
             "invoice" => 1,
             "sales_receipt" => 1
           }

    assert first.counts["applied"] == 2
    assert first.counts["deferred"] == 2
    ids = Enum.sort(Enum.map(expenses, & &1.id)) ++ [receipt.id, blocked.id]
    assert Enum.map(first.rows, & &1.document_id) == ids

    assert Enum.map(first.rows, & &1.status) == [
             :applied,
             :applied,
             :deferred,
             :deferred,
             :blocked
           ]

    second = TotalsRollupBackfill.run(tenant.id, [apply: true, limit: 2] ++ opts)
    assert second.counts["applied"] == 2
    assert second.counts["noop"] == 2
    assert second.counts["blocked"] == 1
    assert second.counts["deferred"] == 0
  end

  test "a partial row can only be completed when its existing values agree" do
    tenant = TenantsFixtures.tenant_fixture()
    conflict = create_invoice_candidate!(tenant.id, "conflicting-subtotal")
    wrong_total = create_invoice_candidate!(tenant.id, "conflicting-total")
    matching = create_invoice_candidate!(tenant.id, "matching-subtotal")

    Repo.with_tenant(tenant.id, fn ->
      Repo.update_all(from(i in Invoice, where: i.id == ^conflict.id),
        set: [subtotal: Decimal.new("90.00")]
      )

      Repo.update_all(from(i in Invoice, where: i.id == ^wrong_total.id),
        set: [total_amount: Decimal.new("99.00")]
      )

      Repo.update_all(from(i in Invoice, where: i.id == ^matching.id),
        set: [subtotal: Decimal.new("100")]
      )
    end)

    for apply? <- [false, true] do
      result =
        TotalsRollupBackfill.run(tenant.id, document_types: [:invoice], apply: apply?, limit: 1)

      by_id = Map.new(result.rows, &{&1.document_id, &1})
      assert result.counts["blocked"] == 2
      assert by_id[conflict.id].reason == {:conflicting_rollup, :subtotal}
      assert by_id[wrong_total.id].reason == {:conflicting_rollup, :total}
      assert by_id[matching.id].status == if(apply?, do: :applied, else: :candidate)
    end

    unchanged = Ash.get!(Invoice, conflict.id, tenant: tenant.id, authorize?: false)
    assert Decimal.equal?(unchanged.subtotal, Decimal.new("90"))
    assert is_nil(unchanged.tax_amount)
    completed = Ash.get!(Invoice, matching.id, tenant: tenant.id, authorize?: false)
    assert Decimal.equal?(completed.subtotal, Decimal.new("100"))
    assert Decimal.equal?(completed.tax_amount, Decimal.new("10"))
  end

  test "apply backfills invoice rollups without creating a new canonical version" do
    tenant = TenantsFixtures.tenant_fixture()

    invoice = create_invoice_candidate!(tenant.id, "inv-rollup-apply")

    latest_before =
      CanonicalVersion
      |> Ash.Query.for_read(:get_latest_for_document, %{document_id: invoice.id})
      |> Ash.read_one!(tenant: tenant.id, authorize?: false)

    result = TotalsRollupBackfill.run(tenant.id, document_types: [:invoice], apply: true)

    assert result.counts["applied"] == 1
    assert result.counts["failed"] == 0

    applied_row = Enum.find(result.rows, &(&1.document_id == invoice.id))
    assert applied_row.status == :applied

    updated_invoice = Ash.get!(Invoice, invoice.id, tenant: tenant.id, authorize?: false)
    assert updated_invoice.subtotal == Decimal.new("100.00")
    assert updated_invoice.tax_amount == Decimal.new("10.00")
    assert updated_invoice.discount_amount == Decimal.new("5.00")

    latest_after =
      CanonicalVersion
      |> Ash.Query.for_read(:get_latest_for_document, %{document_id: invoice.id})
      |> Ash.read_one!(tenant: tenant.id, authorize?: false)

    versions =
      CanonicalVersion
      |> Ash.Query.for_read(:list_for_document, %{document_id: invoice.id})
      |> Ash.read!(tenant: tenant.id, authorize?: false)

    assert latest_after.id == latest_before.id
    assert length(versions) == 1
  end

  test "apply backfills sales receipt rollups without creating a new canonical version" do
    tenant = TenantsFixtures.tenant_fixture()

    sales_receipt = create_sales_receipt_candidate!(tenant.id, "sr-rollup-apply")

    latest_before =
      CanonicalVersion
      |> Ash.Query.for_read(:get_latest_for_document, %{document_id: sales_receipt.id})
      |> Ash.read_one!(tenant: tenant.id, authorize?: false)

    result = TotalsRollupBackfill.run(tenant.id, document_types: [:sales_receipt], apply: true)

    assert result.counts["applied"] == 1
    assert result.counts["failed"] == 0

    applied_row = Enum.find(result.rows, &(&1.document_id == sales_receipt.id))
    assert applied_row.status == :applied

    updated_sales_receipt =
      Ash.get!(SalesReceipt, sales_receipt.id, tenant: tenant.id, authorize?: false)

    assert updated_sales_receipt.subtotal == Decimal.new("100.00")
    assert updated_sales_receipt.tax_amount == Decimal.new("10.00")
    assert updated_sales_receipt.discount_amount == Decimal.new("5.00")

    latest_after =
      CanonicalVersion
      |> Ash.Query.for_read(:get_latest_for_document, %{document_id: sales_receipt.id})
      |> Ash.read_one!(tenant: tenant.id, authorize?: false)

    versions =
      CanonicalVersion
      |> Ash.Query.for_read(:list_for_document, %{document_id: sales_receipt.id})
      |> Ash.read!(tenant: tenant.id, authorize?: false)

    assert latest_after.id == latest_before.id
    assert length(versions) == 1
  end

  test "dry run surfaces compatibility-only invoice candidates" do
    tenant = TenantsFixtures.tenant_fixture()

    invoice =
      create_invoice_candidate!(tenant.id, "inv-rollup-compat-only", include_calculation?: false)

    result = TotalsRollupBackfill.run(tenant.id, document_types: [:invoice])

    assert result.counts["scanned"] == 1
    assert result.counts["candidates"] == 1

    invoice_row = Enum.find(result.rows, &(&1.document_id == invoice.id))
    assert invoice_row.status == :candidate
    assert invoice_row.replacement_source == :compatibility
    assert invoice_row.backfill_totals.subtotal == Decimal.new("100.00")
    assert invoice_row.backfill_totals.tax == Decimal.new("10.00")
    assert invoice_row.backfill_totals.discounts == Decimal.new("5.00")
    assert invoice_row.backfill_totals.total == Decimal.new("105.00")
  end

  test "dry run blocks suspicious compatibility-only invoice totals" do
    tenant = TenantsFixtures.tenant_fixture()

    invoice =
      create_invoice_candidate!(tenant.id, "inv-rollup-suspicious",
        include_calculation?: false,
        payload: suspicious_invoice_payload()
      )

    result = TotalsRollupBackfill.run(tenant.id, document_types: [:invoice])

    assert result.counts["scanned"] == 1
    assert result.counts["blocked"] == 1

    invoice_row = Enum.find(result.rows, &(&1.document_id == invoice.id))
    assert invoice_row.status == :blocked
    assert invoice_row.reason == {:unsafe_classification, :needs_review}
  end

  test "apply backfills expense rollups from resource totals and fills total_amount" do
    tenant = TenantsFixtures.tenant_fixture()

    expense = create_expense_candidate!(tenant.id, "exp-rollup-apply")

    result = TotalsRollupBackfill.run(tenant.id, document_types: [:expense], apply: true)

    assert result.counts["applied"] == 1
    assert result.counts["failed"] == 0

    applied_row = Enum.find(result.rows, &(&1.document_id == expense.id))
    assert applied_row.status == :applied
    assert applied_row.replacement_source == :resource

    updated_expense = Ash.get!(Expense, expense.id, tenant: tenant.id, authorize?: false)
    assert updated_expense.subtotal == Decimal.new("100.00")
    assert updated_expense.tax_amount == Decimal.new("8.00")
    assert updated_expense.discount_amount == Decimal.new("0")
    assert updated_expense.total_amount == Decimal.new("108.00")
  end

  defp create_invoice_candidate!(tenant_id, source_id, opts \\ []) do
    invoice =
      ingest_canonical_invoice!(
        %{
          tenant_id: tenant_id,
          canonical: %{
            "source_id" => source_id,
            "source_system" => "manual",
            "document_number" => "INV-#{source_id}",
            "currency" => "USD",
            "total_amount" => Decimal.new("105.00"),
            "status" => "approved",
            "issued_at" => ~U[2026-04-20 12:00:00.000000Z]
          }
        },
        tenant: tenant_id
      )

    include_calculation? = Keyword.get(opts, :include_calculation?, true)
    payload = Keyword.get(opts, :payload, invoice_payload(include_calculation?))

    {:ok, _version} =
      create_version_from_payload(
        tenant_id,
        invoice.id,
        "finance.invoice",
        payload
      )

    invoice
  end

  defp invoice_payload(true) do
    %{
      "currency" => "USD",
      "total_amount" => "105.00",
      "status" => "approved",
      "totals" => %{
        "subtotal" => "100.00",
        "tax" => "10.00",
        "discounts" => "5.00",
        "total" => "105.00"
      },
      "metadata" => %{
        "calculation" => %{
          "totals" => %{
            "currency" => "USD",
            "subtotal" => "100.00",
            "discount" => "5.00",
            "shipping" => "0.00",
            "tax" => "10.00",
            "fee" => "0.00",
            "duty" => "0.00",
            "withholding" => "0.00",
            "rounding" => "0.00",
            "total" => "105.00"
          }
        }
      }
    }
  end

  defp invoice_payload(false) do
    %{
      "currency" => "USD",
      "total_amount" => "105.00",
      "status" => "approved",
      "totals" => %{
        "subtotal" => "100.00",
        "tax" => "10.00",
        "discounts" => "5.00",
        "total" => "105.00"
      }
    }
  end

  defp suspicious_invoice_payload do
    %{
      "currency" => "USD",
      "total_amount" => "1881.25",
      "status" => "approved",
      "totals" => %{
        "subtotal" => "0.00",
        "tax" => "1881.25",
        "discounts" => "0.00",
        "total" => "1881.25"
      }
    }
  end

  defp create_sales_receipt_candidate!(tenant_id, source_id) do
    sales_receipt =
      ingest_sales_receipt!(
        %{
          tenant_id: tenant_id,
          source_system: "manual",
          source_id: source_id,
          document_number: "SR-#{source_id}",
          approval_status: :approved,
          currency: "USD",
          total_amount: Decimal.new("105.00"),
          receipt_date: ~D[2026-04-20],
          metadata: %{}
        },
        tenant: tenant_id
      )

    {:ok, _version} =
      create_version_from_payload(
        tenant_id,
        sales_receipt.id,
        "finance.sales_receipt",
        %{
          "currency" => "USD",
          "total_amount" => "105.00",
          "status" => "approved",
          "totals" => %{
            "subtotal" => "100.00",
            "tax" => "10.00",
            "discounts" => "5.00",
            "total" => "105.00"
          },
          "metadata" => %{
            "calculation" => %{
              "totals" => %{
                "currency" => "USD",
                "subtotal" => "100.00",
                "discount" => "5.00",
                "shipping" => "0.00",
                "tax" => "10.00",
                "fee" => "0.00",
                "duty" => "0.00",
                "withholding" => "0.00",
                "rounding" => "0.00",
                "total" => "105.00"
              }
            }
          }
        }
      )

    sales_receipt
  end

  defp create_expense_candidate!(tenant_id, source_id) do
    expense =
      create_expense!(
        %{
          tenant_id: tenant_id,
          source_system: "manual",
          source_id: source_id,
          amount: Decimal.new("108.00"),
          tax_amount: Decimal.new("8.00"),
          expense_date: ~D[2026-04-20],
          currency: "USD",
          description: "Expense rollup candidate"
        },
        tenant: tenant_id
      )

    Repo.with_tenant(tenant_id, fn ->
      {1, nil} =
        Repo.update_all(
          from(e in Expense, where: e.tenant_id == ^tenant_id and e.id == ^expense.id),
          set: [total_amount: nil, subtotal: nil, discount_amount: nil]
        )
    end)

    Ash.get!(Expense, expense.id, tenant: tenant_id, authorize?: false)
  end

  defp create_version_from_payload(tenant_id, document_id, document_type, payload) do
    payload_hash =
      :crypto.hash(
        :sha256,
        "#{document_id}-#{document_type}-#{System.unique_integer([:positive])}"
      )
      |> Base.encode16(case: :lower)

    canonical = %{
      total_amount: payload["total_amount"],
      currency: payload["currency"],
      status: payload["status"],
      issued_at: ~U[2026-04-20 12:00:00.000000Z]
    }

    CanonicalVersion
    |> Ash.Changeset.for_create(
      :create_from_canonical,
      %{
        tenant_id: tenant_id,
        document_id: document_id,
        document_type: document_type,
        canonical: canonical,
        payload_map: payload,
        payload_hash: payload_hash
      },
      tenant: tenant_id
    )
    |> Ash.create(tenant: tenant_id)
  end
end
