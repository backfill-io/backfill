# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.InvoicePolicyIntegrationTest do
  @moduledoc """
  Integration tests for invoice → CanonicalVersion → policy execution → JournalEntry flow.

  Tests the complete pipeline: InvoiceReactor creates Invoice + CanonicalVersion + enqueues
  RunPoliciesWorker, which executes InvoicePack to create JournalEntry.
  """
  use Backfill.DataCase, async: false

  @moduletag sandbox_isolation: "REPEATABLE READ"
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.{AccountsFixtures, Tenants}
  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Workflow
  alias Backfill.Inbound.Finance.InvoiceReactor
  alias Backfill.Ledger.PolicyJournalApproval
  alias Backfill.Policies.Engine
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.TenantConnection
  alias Backfill.Workers.RunPoliciesWorker
  import Backfill.TenantsFixtures
  require Ash.Query

  describe "invoice policy execution integration" do
    setup do
      tenant = tenant_fixture(with_default_chart: true)

      connection =
        TenantConnection
        |> Ash.Changeset.for_create(:create, %{
          connector: "test",
          connection_id: "test_conn_#{System.unique_integer([:positive])}",
          label: "Test Connection",
          enabled: true,
          config: %{}
        })
        |> Ash.create!(tenant: tenant.id)

      {:ok, tenant: tenant, connection: connection}
    end

    test "invoice reactor creates version and enqueues policy", %{
      tenant: tenant,
      connection: connection
    } do
      payload = %{
        "invoice_id" => "inv_#{System.unique_integer([:positive])}",
        "issued_at" => "2026-01-15T12:00:00Z",
        "customer_name" => "Acme Corp",
        "total_amount" => "500.00",
        "currency" => "USD",
        "status" => "open",
        "source_system" => "test",
        "connection_id" => connection.id,
        "lines" => [
          %{"amount" => "400.00", "description" => "Consulting Services", "sku" => "SVC-001"},
          %{"amount" => "100.00", "description" => "Setup Fee", "sku" => "FEE-001"}
        ]
      }

      # Run the reactor
      {:ok, result} =
        Reactor.run(InvoiceReactor, %{tenant: tenant, payload: payload})

      # Verify Invoice document created
      assert result.document_type == "finance.invoice"
      assert result.document_id
      assert result.document_version_id

      # Verify CanonicalVersion created with correct document_type
      version_id = result.document_version_id

      version =
        CanonicalVersion
        |> Ash.Query.filter(id == ^version_id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      assert version.document_type == "finance.invoice"
      assert version.document_id == result.document_id

      # Verify Oban job enqueued
      assert_enqueued(
        worker: RunPoliciesWorker,
        args: %{version_id: result.document_version_id, tenant_id: tenant.id}
      )
    end

    test "running policy creates journal entry for invoice", %{
      tenant: tenant,
      connection: connection
    } do
      payload = %{
        "invoice_id" => "inv_je_#{System.unique_integer([:positive])}",
        "issued_at" => "2026-01-15T12:00:00Z",
        "customer_name" => "Test Customer",
        "total_amount" => "1000.00",
        "currency" => "USD",
        "status" => "open",
        "source_system" => "test",
        "connection_id" => connection.id,
        "lines" => [
          %{"amount" => "800.00", "description" => "Product A", "sku" => "PROD-A"},
          %{"amount" => "200.00", "description" => "Product B", "sku" => "PROD-B"}
        ]
      }

      # Create invoice and version via reactor
      {:ok, reactor_result} =
        Reactor.run(InvoiceReactor, %{tenant: tenant, payload: payload})

      # Load the version for policy execution
      version_id = reactor_result.document_version_id

      version =
        CanonicalVersion
        |> Ash.Query.filter(id == ^version_id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      # Run policy execution directly
      {:ok, [policy_result]} = Engine.run_for_canonical(version)
      assert {:ok, run} = policy_result
      assert run.status == :completed
      assert run.journal_entry_id

      # Verify Journal Entry created
      je = Ledger.read_one_journal_entry!(run.journal_entry_id, tenant: tenant.id)
      assert je.status == :posted
      assert je.memo =~ "Test Customer" or je.memo =~ "Invoice"

      # Load and verify lines
      je = Ash.load!(je, :lines, tenant: tenant.id)
      assert length(je.lines) >= 2
      assert je.functional_currency == "USD"
      assert je.primary_transaction_currency == "USD"
      assert je.currency_conversion_status == :not_required
      assert je.currency_schema_version == 1

      assert Enum.all?(je.lines, fn line ->
               line.transaction_currency == "USD" and line.functional_currency == "USD" and
                 line.valuation_basis == :current and
                 line.exchange_rate_source == "not_required"
             end)

      # AR debit line
      ar_line = Enum.find(je.lines, & &1.debit_amount)
      assert ar_line
      assert Decimal.equal?(ar_line.debit_amount, Decimal.new("1000.00"))

      # Revenue credit line(s)
      credit_lines = Enum.filter(je.lines, & &1.credit_amount)

      total_credits =
        credit_lines
        |> Enum.map(& &1.credit_amount)
        |> Enum.reduce(Decimal.new("0"), &Decimal.add/2)

      assert Decimal.equal?(total_credits, Decimal.new("1000.00"))
    end

    test "invoice update creates new version with parent chain", %{
      tenant: tenant,
      connection: connection
    } do
      base_id = "inv_update_#{System.unique_integer([:positive])}"

      # First invoice
      payload_v1 = %{
        "invoice_id" => base_id,
        "issued_at" => "2026-01-15T12:00:00Z",
        "customer_name" => "Version Test Customer",
        "total_amount" => "500.00",
        "currency" => "USD",
        "status" => "draft",
        "source_system" => "test",
        "connection_id" => connection.id,
        "lines" => [
          %{"amount" => "500.00", "description" => "Initial Order", "sku" => "ORD-001"}
        ]
      }

      {:ok, result_v1} =
        Reactor.run(InvoiceReactor, %{tenant: tenant, payload: payload_v1})

      # Update with different amount
      payload_v2 = %{
        "invoice_id" => base_id,
        "issued_at" => "2026-01-15T12:00:00Z",
        "customer_name" => "Version Test Customer",
        "total_amount" => "750.00",
        "currency" => "USD",
        "status" => "open",
        "source_system" => "test",
        "connection_id" => connection.id,
        "lines" => [
          %{"amount" => "500.00", "description" => "Initial Order", "sku" => "ORD-001"},
          %{"amount" => "250.00", "description" => "Additional Item", "sku" => "ORD-002"}
        ]
      }

      {:ok, result_v2} =
        Reactor.run(InvoiceReactor, %{tenant: tenant, payload: payload_v2})

      # Same document, different versions
      assert result_v1.document_id == result_v2.document_id
      assert result_v1.document_version_id != result_v2.document_version_id

      # V2 should have V1 as parent
      v2_id = result_v2.document_version_id

      v2 =
        CanonicalVersion
        |> Ash.Query.filter(id == ^v2_id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      assert v2.parent_version_id == result_v1.document_version_id

      # V2 should have changes computed
      assert is_map(v2.changes)
    end

    test "out-of-order invoice jobs and retries preserve the latest draft for a single approval",
         %{tenant: tenant, connection: connection} do
      {:ok, tenant} = Tenants.update_tenant(tenant, %{posting_mode: :require_approval})
      {_, _, _, actor} = AccountsFixtures.user_with_role_fixture(:accountant, %{tenant: tenant})
      invoice_id = Ecto.UUID.generate()

      [{v1, older}, {v2, latest}] =
        for amount <- ["500.00", "750.00"] do
          payload = %{
            "invoice_id" => invoice_id,
            "issued_at" => "2026-01-15T12:00:00Z",
            "customer_name" => "Acme Corp",
            "total_amount" => amount,
            "currency" => "USD",
            "approval_status" => "approved",
            "source_system" => "test",
            "connection_id" => connection.id,
            "lines" => [%{"amount" => amount, "description" => "Consulting", "sku" => "SVC"}]
          }

          {:ok, result} = Reactor.run(InvoiceReactor, %{tenant: tenant, payload: payload})
          version_id = result.document_version_id
          [job] = all_enqueued(worker: RunPoliciesWorker, args: %{version_id: version_id})
          {result, job}
        end

      assert v1.document_id == v2.document_id
      assert v1.document_version_id != v2.document_version_id

      assert :ok = RunPoliciesWorker.perform(latest)
      assert [draft] = Ledger.list_journal_entries!(tenant: tenant.id)
      assert draft.status == :draft
      assert draft.canonical_document_version_id == v2.document_version_id
      assert {:ok, review} = PolicyJournalApproval.review(actor, draft.id)
      debit = Enum.find(review.entry.lines, & &1.debit_amount)
      assert Decimal.equal?(debit.debit_amount, "750")

      assert :ok = RunPoliciesWorker.perform(older)
      assert :ok = RunPoliciesWorker.perform(latest)
      assert {:ok, posted} = PolicyJournalApproval.approve(actor, draft.id, review.digest)
      assert posted.id == draft.id
      assert posted.approval_status == :approved

      assert {:error, :stale_review} =
               PolicyJournalApproval.approve(actor, draft.id, review.digest)

      assert [entry] = Ledger.list_journal_entries!(tenant: tenant.id)
      assert entry.id == draft.id
      assert entry.status == :posted
    end

    test "worker performs policy execution successfully", %{
      tenant: tenant,
      connection: connection
    } do
      payload = %{
        "invoice_id" => "inv_worker_#{System.unique_integer([:positive])}",
        "issued_at" => "2026-01-15T12:00:00Z",
        "customer_name" => "Worker Test Co",
        "total_amount" => "350.00",
        "currency" => "USD",
        "status" => "open",
        "source_system" => "test",
        "connection_id" => connection.id,
        "lines" => [
          %{"amount" => "350.00", "description" => "Service", "sku" => "SVC-001"}
        ]
      }

      {:ok, result} =
        Reactor.run(InvoiceReactor, %{tenant: tenant, payload: payload})

      # Execute the worker directly
      job_args = %{"version_id" => result.document_version_id, "tenant_id" => tenant.id}
      job = %Oban.Job{args: job_args}

      assert :ok = RunPoliciesWorker.perform(job)

      # Verify JE was created
      runs =
        Workflow.list_policy_runs!(
          query: [filter: [canonical_document_version_id: result.document_version_id]],
          tenant: tenant.id
        )

      assert length(runs) == 1
      run = hd(runs)
      assert run.status == :completed
      assert run.journal_entry_id
    end
  end
end
