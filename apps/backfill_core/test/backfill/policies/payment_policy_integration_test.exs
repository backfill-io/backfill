# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.PaymentPolicyIntegrationTest do
  @moduledoc """
  Integration tests for payment → CanonicalVersion → policy execution → JournalEntry flow.

  Tests the complete pipeline: PaymentReactor creates Payment + CanonicalVersion + enqueues
  RunPoliciesWorker, which executes PaymentPack to create JournalEntry.
  """
  use Backfill.DataCase, async: false

  @moduletag sandbox_isolation: "REPEATABLE READ"
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Workflow
  alias Backfill.Inbound.Finance.PaymentReactor
  alias Backfill.LedgerCI.TransitionPlanner
  alias Backfill.LedgerCI.TransitionPlanner.Preparation
  alias Backfill.Policies.Engine
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.TenantConnection
  alias Backfill.Tenants
  alias Backfill.Workers.RunPoliciesWorker
  import Backfill.TenantsFixtures
  require Ash.Query

  @occurred_at "2026-01-15T12:00:00Z"

  describe "payment policy execution integration" do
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

    test "payment reactor creates version and enqueues policy", %{
      tenant: tenant,
      connection: connection
    } do
      payload = %{
        "payment_id" => "pay_#{System.unique_integer([:positive])}",
        "customer_id" => "cus_123",
        "amount" => "100.00",
        "currency" => "USD",
        "status" => "completed",
        "payment_method" => "card",
        "occurred_at" => @occurred_at,
        "source_system" => "test",
        "connection_id" => connection.id
      }

      # Run the reactor
      {:ok, result} =
        Reactor.run(PaymentReactor, %{tenant: tenant, payload: payload})

      # Verify Payment document created
      assert result.document_type == "payment"
      assert result.document_id
      assert result.document_version_id

      # Verify CanonicalVersion created with correct document_type
      version_id = result.document_version_id

      version =
        CanonicalVersion
        |> Ash.Query.filter(id == ^version_id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      assert version.document_type == "payment"
      assert version.document_id == result.document_id
      # Amount is stored as string from canonical, format may vary
      assert version.payload["amount"] in ["100", "100.00", "100.0"]

      # Verify Oban job enqueued
      assert_enqueued(
        worker: RunPoliciesWorker,
        args: %{version_id: result.document_version_id, tenant_id: tenant.id}
      )
    end

    test "running policy creates journal entry for payment", %{
      tenant: tenant,
      connection: connection
    } do
      payload = %{
        "payment_id" => "pay_je_#{System.unique_integer([:positive])}",
        "customer_id" => "cus_456",
        "customer_name" => "Test Customer",
        "amount" => "250.00",
        "currency" => "USD",
        "status" => "completed",
        "payment_method" => "bank_transfer",
        "occurred_at" => @occurred_at,
        "source_system" => "test",
        "connection_id" => connection.id
      }

      # Create payment and version via reactor
      {:ok, reactor_result} =
        Reactor.run(PaymentReactor, %{tenant: tenant, payload: payload})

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
      assert je.memo =~ "bank_transfer"

      # Load and verify lines
      je = Ash.load!(je, :lines, tenant: tenant.id)
      assert length(je.lines) == 2

      # Cash debit line
      cash_line = Enum.find(je.lines, & &1.debit_amount)
      assert Decimal.equal?(cash_line.debit_amount, Decimal.new("250.00"))

      # AR credit line
      ar_line = Enum.find(je.lines, & &1.credit_amount)
      assert Decimal.equal?(ar_line.credit_amount, Decimal.new("250.00"))
    end

    test "a completed receipt creates one unposted journal when the company requires approval",
         %{tenant: tenant, connection: connection} do
      {:ok, tenant} = Tenants.update_tenant(tenant, %{posting_mode: :require_approval})
      [bank] = Ledger.get_account_by_slot!("bank", tenant: tenant.id)
      [ar] = Ledger.get_account_by_slot!("ar", tenant: tenant.id)

      payload = %{
        "payment_id" => "pay_approval",
        "customer_id" => "cus_approval",
        "deposit_to_account_id" => bank.id,
        "amount" => "75.00",
        "currency" => "USD",
        "status" => "completed",
        "occurred_at" => @occurred_at,
        "source_system" => "test",
        "connection_id" => connection.id
      }

      assert {:ok, result} = Reactor.run(PaymentReactor, %{tenant: tenant, payload: payload})
      version_id = result.document_version_id
      version = Ash.get!(CanonicalVersion, version_id, tenant: tenant.id)
      assert version.payload["status"] == "completed"
      refute version.payload["approval_status"]

      [job] = all_enqueued(worker: RunPoliciesWorker, args: %{version_id: version_id})
      assert :ok = RunPoliciesWorker.perform(job)
      assert :ok = RunPoliciesWorker.perform(job)

      assert [entry] = Ledger.list_journal_entries!(tenant: tenant.id)
      assert entry.status == :draft
      assert is_nil(entry.posted_at)
      assert entry.lineage_kind == :policy_run
      assert entry.canonical_document_version_id == version_id
      %{lines: lines} = Ash.load!(entry, :lines, tenant: tenant.id)
      assert length(lines) == 2
      assert Decimal.equal?(Enum.find(lines, &(&1.account_id == bank.id)).debit_amount, "75")
      assert Decimal.equal?(Enum.find(lines, &(&1.account_id == ar.id)).credit_amount, "75")

      assert {:ok, [bundle]} = Preparation.prepare(version)
      assert bundle.posting_mode == :require_approval
      assert {:ok, %{lines: [_, _]}} = bundle.execution_result
      assert {:ok, plan} = TransitionPlanner.plan_transition(version, [bundle], [], [], [])
      assert plan.status == :requires_expanded_review
      assert plan.entries_created == []
    end

    test "persists immutable settlement allocation economics on journal lines", %{
      tenant: tenant,
      connection: connection
    } do
      payload = %{
        "payment_id" => "pay_snapshot_#{System.unique_integer([:positive])}",
        "customer_id" => "cus_snapshot",
        "amount" => "100.00",
        "currency" => "USD",
        "status" => "completed",
        "occurred_at" => @occurred_at,
        "source_system" => "test",
        "connection_id" => connection.id,
        "allocations" => [
          %{
            "allocation_id" => "allocation-snapshot-1",
            "invoice_id" => "invoice-snapshot-1",
            "amount" => "100.00",
            "document_amount" => "100.00",
            "document_currency" => "USD",
            "settlement_amount" => "100.00",
            "settlement_currency" => "USD",
            "original_document_amount" => "100.00",
            "original_functional_carrying_amount" => "100.00",
            "previously_applied_document_amount" => "0",
            "previously_relieved_functional_amount" => "0",
            "historical_rate" => "1",
            "historical_rate_date" => "2026-07-10",
            "historical_rate_source" => "original_document_posting",
            "historical_rate_metadata" => %{"version_id" => "invoice-version-1"},
            "final_allocation" => true
          }
        ]
      }

      {:ok, reactor_result} = Reactor.run(PaymentReactor, %{tenant: tenant, payload: payload})

      version =
        CanonicalVersion
        |> Ash.Query.filter(id == ^reactor_result.document_version_id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      assert get_in(version.payload, ["allocations", Access.at(0), "allocation_id"]) ==
               "allocation-snapshot-1"

      {:ok, [policy_result]} = Engine.run_for_canonical(version)
      assert {:ok, run} = policy_result

      entry =
        run.journal_entry_id
        |> Ledger.read_one_journal_entry!(tenant: tenant.id)
        |> Ash.load!(:lines, tenant: tenant.id)

      assert length(entry.lines) == 2

      assert Enum.all?(entry.lines, fn line ->
               snapshot = line.metadata["settlement_allocation"]

               line.metadata["settlement_allocation_key"] == "allocation-snapshot-1" and
                 snapshot["document_currency"] == "USD" and
                 snapshot["functional_currency"] == "USD" and
                 Decimal.equal?(
                   Decimal.new(to_string(snapshot["relieved_functional_amount"])),
                   Decimal.new("100.00")
                 ) and
                 Decimal.equal?(
                   Decimal.new(to_string(snapshot["settlement_functional_amount"])),
                   Decimal.new("100.00")
                 )
             end)

      assert {:ok, [ok: :already_processed]} = Engine.run_for_canonical(version)

      runs =
        Workflow.list_policy_runs!(
          query: [filter: [canonical_document_version_id: version.id]],
          tenant: tenant.id
        )

      assert length(runs) == 1
      assert hd(runs).journal_entry_id == entry.id
    end

    test "payment update creates new version with parent chain", %{
      tenant: tenant,
      connection: connection
    } do
      base_id = "pay_update_#{System.unique_integer([:positive])}"

      # First payment
      payload_v1 = %{
        "payment_id" => base_id,
        "customer_id" => "cus_789",
        "amount" => "100.00",
        "currency" => "USD",
        "status" => "pending",
        "occurred_at" => @occurred_at,
        "source_system" => "test",
        "connection_id" => connection.id
      }

      {:ok, result_v1} =
        Reactor.run(PaymentReactor, %{tenant: tenant, payload: payload_v1})

      # Update with different amount
      payload_v2 = %{
        "payment_id" => base_id,
        "customer_id" => "cus_789",
        "amount" => "150.00",
        "currency" => "USD",
        "status" => "completed",
        "occurred_at" => @occurred_at,
        "source_system" => "test",
        "connection_id" => connection.id
      }

      {:ok, result_v2} =
        Reactor.run(PaymentReactor, %{tenant: tenant, payload: payload_v2})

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

      # V2 should have changes computed (assuming payload differs)
      assert is_map(v2.changes)
    end

    test "worker performs policy execution successfully", %{
      tenant: tenant,
      connection: connection
    } do
      payload = %{
        "payment_id" => "pay_worker_#{System.unique_integer([:positive])}",
        "customer_id" => "cus_worker",
        "amount" => "75.00",
        "currency" => "USD",
        "status" => "completed",
        "occurred_at" => @occurred_at,
        "source_system" => "test",
        "connection_id" => connection.id
      }

      {:ok, result} =
        Reactor.run(PaymentReactor, %{tenant: tenant, payload: payload})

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
