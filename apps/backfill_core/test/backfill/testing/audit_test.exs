# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Testing.AuditTest do
  use Backfill.DataCase, async: false

  @moduletag sandbox_isolation: "REPEATABLE READ"

  import Backfill.TenantsFixtures
  import Ecto.Query

  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Inbox, Ledger}
  alias Backfill.Quarantine
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.JournalEntryLine
  alias Backfill.Testing.{Audit, Runner, Scenario, SemanticSnapshot}

  test "distinct legacy events can have the same document payload" do
    tenant = tenant_fixture(with_default_chart: true)
    record = %{id: Ecto.UUID.generate(), document_date: ~D[2026-06-01]}
    payload = %{"currency" => "USD", "total_amount" => "10.00"}

    [first, second] =
      for event <- ["first", "second"] do
        {:ok, version} =
          Versioning.create_version(record, "finance.invoice", tenant.id,
            payload_map: payload,
            legacy_event_claim_digest: Scenario.hash(%{event: event}),
            legacy_intent_digest: Scenario.hash(payload),
            provenance_coverage_reason: "after_save_hook_legacy_unsupported"
          )

        version
      end

    assert first.id != second.id
    assert first.payload_hash == second.payload_hash
    audit = Audit.run(tenant, ["ledger.source_identities_unique"])

    assert [%{"status" => "passed", "actual" => %{"canonical_duplicates" => 0}}] =
             audit["checks"]
  end

  test "duplicate active journal sources still fail the identity audit" do
    tenant = tenant_fixture(with_default_chart: true)

    for number <- ["first", "second"] do
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_number: number,
          entry_date: ~D[2026-06-01],
          currency: "USD",
          status: :draft,
          source_system: "test",
          source_id: "repeated-source"
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    audit = Audit.run(tenant, ["ledger.source_identities_unique"])

    assert [%{"status" => "failed", "actual" => %{"journal_duplicates" => 1}}] =
             audit["checks"]
  end

  test "detects a canonical version with no posting or pending policy job" do
    tenant = tenant_fixture(with_default_chart: true)
    payload = %{"source_id" => "silent-gap", "currency" => "USD", "total_amount" => "10.00"}

    version =
      Ash.create!(
        CanonicalVersion,
        %{
          tenant_id: tenant.id,
          document_id: Ecto.UUID.generate(),
          document_type: "finance.invoice",
          currency: "USD",
          total_amount: Decimal.new("10.00"),
          document_date: ~D[2026-06-01],
          recorded_at: ~U[2026-06-01 12:00:00Z],
          payload_hash: Scenario.hash(payload),
          payload: payload
        },
        tenant: tenant.id,
        authorize?: false
      )

    audit = Audit.run(tenant, ["ledger.no_silent_posting_gaps"], as_of: ~D[2026-06-30])
    [check] = audit["checks"]

    assert audit["status"] == "failed"
    assert check["status"] == "failed"
    assert version.id in check["record_ids"]
  end

  test "detects an introduced ledger and financial statement mismatch" do
    assert {:ok, scenario} = Scenario.load_id("service_company_usd")

    evidence_dir =
      Path.join(System.tmp_dir!(), "audit-mismatch-#{System.unique_integer([:positive])}")

    assert {:ok, result} = Runner.run(scenario, evidence_dir: evidence_dir)

    Repo.with_tenant(result.context.tenant.id, fn ->
      line =
        Repo.one!(
          from(line in JournalEntryLine,
            join: entry in assoc(line, :journal_entry),
            where: line.tenant_id == ^result.context.tenant.id,
            where: entry.status == :posted,
            where: entry.entry_date <= ^~D[2026-06-30],
            where: not is_nil(line.debit_amount),
            limit: 1
          )
        )

      new_debit = Decimal.add(line.functional_debit_amount || 0, 1)
      new_transaction_debit = Decimal.add(line.transaction_debit_amount || 0, 1)

      assert {1, nil} =
               Repo.update_all(
                 from(row in JournalEntryLine, where: row.id == ^line.id),
                 set: [
                   debit_amount: new_debit,
                   functional_debit_amount: new_debit,
                   transaction_debit_amount: new_transaction_debit
                 ]
               )
    end)

    audit =
      Audit.run(
        result.context.tenant,
        [
          "ledger.balanced",
          "ledger.transaction_currency_balanced",
          "reports.financial_statements_reconcile"
        ],
        as_of: ~D[2026-06-30]
      )

    assert audit["status"] == "failed"
    assert Enum.all?(audit["checks"], &(&1["status"] == "failed"))
  end

  test "records an explicitly downgraded invariant without failing the audit" do
    tenant = tenant_fixture(with_default_chart: true)

    audit =
      Audit.run(
        tenant,
        [%{"id" => "unknown.expected_limitation", "severity" => "warning"}],
        as_of: ~D[2026-06-30]
      )

    assert audit["status"] == "passed"
    assert [%{"status" => "failed", "severity" => "warning"}] = audit["checks"]
  end

  test "detects a user audit event without actor attribution" do
    tenant = tenant_fixture(with_default_chart: true)
    log_id = Ecto.UUID.generate()

    Repo.with_tenant(tenant.id, fn ->
      Repo.query!(
        """
        INSERT INTO audit_logs
          (id, tenant_id, actor_type, action, summary, metadata, inserted_at)
        VALUES ($1, $2, 'user', 'invoice.update', 'missing actor fixture', '{}'::jsonb, now())
        """,
        [Ecto.UUID.dump!(log_id), Ecto.UUID.dump!(tenant.id)]
      )
    end)

    audit = Audit.run(tenant, ["operations.audit_attribution"], as_of: ~D[2026-06-30])

    assert audit["status"] == "failed"
    assert [%{"record_ids" => [^log_id], "status" => "failed"}] = audit["checks"]
  end

  test "accepts only the exact expected retired quarantine and inbox task" do
    tenant = tenant_fixture(with_default_chart: true)

    assert {:ok, expected_record} =
             Quarantine.create(%{
               workflow: "inbound.invoice",
               reason: "invalid_payload",
               tenant_id: tenant.id,
               payload: %{"document_type" => "invoice", "payload" => %{}},
               details: %{"errors" => %{"invoice_id" => ["can't be blank"]}}
             })

    assert {:ok, expected_task} =
             Inbox.get_task_for_source("quarantine_record", expected_record.id,
               tenant: tenant.id,
               authorize?: false
             )

    assertions = ["operations.no_unexpected_quarantine", "operations.no_unexpected_inbox"]

    audit =
      Audit.run(tenant, assertions,
        expected_quarantine_ids: [expected_record.id],
        expected_inbox_task_ids: [expected_task.id]
      )

    assert audit["status"] == "passed"

    assert [
             %{"actual" => %{"expected_quarantines" => 1, "unexpected_quarantines" => 0}},
             %{"actual" => %{"expected_error_tasks" => 1, "unexpected_error_tasks" => 0}}
           ] = audit["checks"]

    assert {:ok, unexpected_record} =
             Quarantine.create(%{
               workflow: "inbound.customer",
               reason: "invalid_payload",
               tenant_id: tenant.id,
               payload: %{"document_type" => "customer", "payload" => %{}},
               details: %{"errors" => %{"customer_id" => ["can't be blank"]}}
             })

    assert {:ok, unexpected_task} =
             Inbox.get_task_for_source("quarantine_record", unexpected_record.id,
               tenant: tenant.id,
               authorize?: false
             )

    audit =
      Audit.run(tenant, assertions,
        expected_quarantine_ids: [expected_record.id],
        expected_inbox_task_ids: [expected_task.id]
      )

    assert audit["status"] == "failed"
    assert [quarantine_check, inbox_check] = audit["checks"]
    assert quarantine_check["record_ids"] == [unexpected_record.id]
    assert inbox_check["record_ids"] == [unexpected_task.id]
  end

  test "rejects missing and resolved expected quarantine and inbox records" do
    tenant = tenant_fixture(with_default_chart: true)
    assertions = ["operations.no_unexpected_quarantine", "operations.no_unexpected_inbox"]
    missing_record_id = Ecto.UUID.generate()
    missing_task_id = Ecto.UUID.generate()

    missing_audit =
      Audit.run(tenant, assertions,
        expected_quarantine_ids: [missing_record_id],
        expected_inbox_task_ids: [missing_task_id]
      )

    assert missing_audit["status"] == "failed"
    assert [missing_quarantine, missing_inbox] = missing_audit["checks"]
    assert missing_quarantine["record_ids"] == [missing_record_id]
    assert missing_quarantine["actual"]["missing_expected_quarantines"] == 1
    assert missing_inbox["record_ids"] == [missing_task_id]
    assert missing_inbox["actual"]["missing_expected_error_tasks"] == 1

    assert {:ok, record} =
             Quarantine.create(%{
               workflow: "inbound.invoice",
               reason: "invalid_payload",
               tenant_id: tenant.id,
               payload: %{"document_type" => "invoice", "payload" => %{}},
               details: %{"errors" => %{"invoice_id" => ["can't be blank"]}}
             })

    assert {:ok, task} =
             Inbox.get_task_for_source("quarantine_record", record.id,
               tenant: tenant.id,
               authorize?: false
             )

    assert {:ok, _resolved_record} =
             Quarantine.resolve!(record, %{
               resolved_by: "audit-test",
               resolution: "resolved before browser verification"
             })

    resolved_audit =
      Audit.run(tenant, assertions,
        expected_quarantine_ids: [record.id],
        expected_inbox_task_ids: [task.id]
      )

    assert resolved_audit["status"] == "failed"
    assert [resolved_quarantine, resolved_inbox] = resolved_audit["checks"]
    assert resolved_quarantine["record_ids"] == [record.id]
    assert resolved_inbox["record_ids"] == [task.id]
  end

  test "baseline AP and tenant-isolation scenarios satisfy their declared invariants" do
    for scenario_id <- ["ap_accrual_usd", "tenant_isolation_pair"] do
      assert {:ok, scenario} = Scenario.load_id(scenario_id)

      evidence_dir =
        Path.join(System.tmp_dir!(), "audit-#{scenario_id}-#{System.unique_integer([:positive])}")

      assert {:ok, result} = Runner.run(scenario, evidence_dir: evidence_dir)
      assert result.evidence["status"] == "passed"
    end
  end

  test "semantic snapshots set tenant context for the non-superuser application role" do
    assert {:ok, scenario} = Scenario.load_id("service_company_usd")

    evidence_dir =
      Path.join(System.tmp_dir!(), "rls-snapshot-#{System.unique_integer([:positive])}")

    assert {:ok, result} = Runner.run(scenario, evidence_dir: evidence_dir)

    snapshot =
      with_rls_role(fn ->
        SemanticSnapshot.capture(result.context.tenant.id, ~D[2026-06-30])
      end)

    assert snapshot["counts"]["canonical_versions"] > 0
    assert snapshot["trial_balance"]["balanced"]
  end
end
