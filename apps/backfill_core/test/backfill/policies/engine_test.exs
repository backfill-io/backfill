# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.EngineTest do
  use Backfill.DataCase, async: true

  import Ecto.Query

  @moduletag sandbox_isolation: "REPEATABLE READ"

  alias Backfill.AccountsFixtures
  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Workflow
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Ledger.PolicyJournalApproval
  alias Backfill.Policies.Engine
  alias Backfill.Policies.Registry
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.JournalEntry
  alias Backfill.Resources.PolicyRun
  alias Backfill.Resources.QuarantineRecord
  import Backfill.FinanceFixtures
  import Backfill.TenantsFixtures
  require Ash.Query

  describe "run_for_canonical/1" do
    setup do
      tenant = tenant_fixture(with_default_chart: true)
      {:ok, tenant: tenant}
    end

    test "successfully runs invoice policy for valid canonical version", %{tenant: tenant} do
      # 1. Create Canonical Document
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_123",
            document_type: "invoice",
            document_number: "INV-001",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      # 2. Create Canonical Version (using direct struct or create action if feasible)
      # We'll use create_from_canonical if we can mock the payload map correctly
      # Or just insert directly via Repo for setup speed, but creates are safer
      # CanonicalVersion creation is complex (state machine).
      # Let's try creating it via code interface if we defined one? No.
      # But we can use Ash.create with the resource.

      payload = %{
        "invoice_id" => "inv_123",
        "currency" => "USD",
        "total_amount" => "100.00",
        "customer" => %{"name" => "Test Customer"},
        "lines" => [
          %{"description" => "Service", "amount" => "100.00", "line_type" => "service"}
        ]
      }

      # We can skip create_from_canonical complexity and just insert a raw record for this test
      # since Engine just reads fields.
      version = %CanonicalVersion{
        id: Ecto.UUID.generate(),
        tenant_id: tenant.id,
        document_id: doc.id,
        document_type: "invoice",
        currency: "USD",
        total_amount: Decimal.new("100.00"),
        payload: payload,
        payload_hash: "hash",
        document_date: Date.utc_today(),
        recorded_at: DateTime.utc_now(),
        status: :pending,
        inserted_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now()
      }

      # We need to insert it so Engine can find it if it reloads?
      # Engine passes struct around but might load relationships.
      # Engine loads document if missing. We have doc.
      # But run_single_policy -> create_policy_run -> FK check?
      # PolicyRun has FK to version. So version MUST exist in DB.

      # Ash.Seed.seed!(version) # If available, or Repo.insert!
      # Since version is Ash resource, we can try to create it via Ash action or Repo.
      # Let's use Repo for simple setup.
      version = insert_version!(version)

      # 3. Run Engine
      # Pass version with preloaded document to avoid DB fetch in test (though Engine fetches if missing)
      version_with_doc = Map.put(version, :document, doc)

      assert {:ok, results} = Engine.run_for_canonical(version_with_doc)

      # 4. Assertions
      assert length(results) == 1
      {:ok, run} = hd(results)

      assert run.status == :completed
      assert run.journal_entry_id
      assert is_binary(run.manifest_hash)
      assert byte_size(run.manifest_hash) == 64

      manifest =
        Workflow.get_execution_manifest_by_hash!(run.manifest_hash,
          tenant: tenant.id,
          authorize?: false
        )

      assert manifest.composite_hash == run.manifest_hash
      assert manifest.config_component["policy"]["id"]

      assert manifest.clock_component == %{
               "calendar" => "gregorian",
               "tenant_timezone" => tenant.timezone
             }

      # Check Journal Entry
      je = Ledger.read_one_journal_entry!(run.journal_entry_id, tenant: tenant.id)
      assert je.effective_date == version.document_date
      assert je.posting_period == Calendar.strftime(version.document_date, "%Y-%m")
      # Default posting_mode is :auto_post, so JE is immediately posted
      assert je.status == :posted
      assert je.memo == "Invoice for Test Customer"

      # Check Lines (need to load)
      je = Ash.load!(je, :lines, tenant: tenant.id)
      # AR + Revenue
      assert length(je.lines) == 2

      ar_line = Enum.find(je.lines, & &1.debit_amount)
      rev_line = Enum.find(je.lines, & &1.credit_amount)

      assert Decimal.equal?(ar_line.debit_amount, Decimal.new("100.00"))
      assert Decimal.equal?(rev_line.credit_amount, Decimal.new("100.00"))
    end

    test "handles failures gracefully", %{tenant: tenant} do
      # Create doc and version with invalid payload (missing total)
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_bad",
            document_type: "invoice",
            currency: "USD",
            total_amount: "0.00"
          },
          tenant: tenant.id
        )

      # Create valid version in DB to satisfy constraints
      version =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("0.00"),
          payload: %{},
          payload_hash: "hash_bad",
          document_date: Date.utc_today(),
          recorded_at: DateTime.utc_now(),
          status: :pending,
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        })

      # Modify struct to simulate invalid data for policy
      invalid_version = %{version | total_amount: nil}
      # Also need to ensure document is preloaded/available for Engine
      invalid_version = Map.put(invalid_version, :document, doc)

      assert {:ok, results} = Engine.run_for_canonical(invalid_version)

      {:error, _reason} = hd(results)
      # Verify run state is failed
      # We need to find the run
      runs =
        Workflow.list_policy_runs!(
          query: [filter: [canonical_document_version_id: version.id]],
          tenant: tenant.id
        )

      assert length(runs) == 1
      run = hd(runs)

      assert run.status == :failed
      assert run.error["message"] =~ "Missing required fields"
    end

    test "persists PolicyRun failure state when journal persistence is rejected", %{
      tenant: tenant
    } do
      today = Date.utc_today()

      assert {:ok, _closed_tenant} =
               Backfill.Tenants.set_closing_date(tenant, %{
                 books_closed_through: today,
                 closing_date_enforcement: :hard_block
               })

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_closed_period",
            document_type: "invoice",
            document_number: "INV-CLOSED",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      version =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          payload: %{
            "invoice_id" => "inv_closed_period",
            "currency" => "USD",
            "total_amount" => "100.00",
            "lines" => [%{"description" => "Service", "amount" => "100.00"}]
          },
          payload_hash: "hash_closed_period",
          document_date: today,
          recorded_at: DateTime.utc_now(),
          status: :pending,
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        })

      assert {:ok, [{:error, reason}]} =
               Engine.run_for_canonical(Map.put(version, :document, doc))

      assert PeriodLock.period_closed?(reason)

      refute Repo.exists?(
               from(entry in JournalEntry,
                 where: entry.canonical_document_version_id == ^version.id
               )
             )

      assert [run] =
               Workflow.list_policy_runs!(
                 query: [filter: [canonical_document_version_id: version.id]],
                 tenant: tenant.id
               )

      assert run.status == :failed
      assert run.error["type"] == "period_closed"
      assert is_nil(run.journal_entry_id)
    end

    test "quarantines late versions when a newer posted successor exists", %{tenant: tenant} do
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_late",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      now = DateTime.utc_now()

      v1 =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          payload: %{"invoice_id" => "inv_late", "currency" => "USD", "total_amount" => "100.00"},
          payload_hash: "hash_v1",
          document_date: Date.utc_today(),
          recorded_at: DateTime.add(now, -3600, :second),
          status: :pending,
          latest: false,
          inserted_at: now,
          updated_at: now
        })

      v2 =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("120.00"),
          payload: %{"invoice_id" => "inv_late", "currency" => "USD", "total_amount" => "120.00"},
          payload_hash: "hash_v2",
          document_date: Date.utc_today(),
          recorded_at: now,
          status: :pending,
          latest: true,
          parent_version_id: v1.id,
          inserted_at: now,
          updated_at: now
        })

      v2_with_doc = Map.put(v2, :document, doc)
      assert {:ok, _} = Engine.run_for_canonical(v2_with_doc)

      late =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("90.00"),
          payload: %{"invoice_id" => "inv_late", "currency" => "USD", "total_amount" => "90.00"},
          payload_hash: "hash_late",
          document_date: Date.utc_today(),
          recorded_at: DateTime.add(now, -7200, :second),
          status: :pending,
          latest: false,
          inserted_at: now,
          updated_at: now
        })

      late_with_doc = Map.put(late, :document, doc)
      assert {:ok, :late_data_quarantined} = Engine.run_for_canonical(late_with_doc)

      records =
        QuarantineRecord
        |> Ash.Query.filter(tenant_id == ^tenant.id and reason == "late_data")
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read!()

      assert length(records) == 1
    end

    test "creates reversal entries with swapped lines on newer versions", %{tenant: tenant} do
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_rev",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      now = DateTime.utc_now()

      v1 =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          payload: %{
            "invoice_id" => "inv_rev",
            "currency" => "USD",
            "total_amount" => "100.00",
            "customer" => %{"name" => "Test Customer"},
            "lines" => [
              %{"description" => "Service", "amount" => "100.00"}
            ]
          },
          payload_hash: "hash_rev_v1",
          document_date: Date.utc_today(),
          recorded_at: now,
          status: :pending,
          latest: false,
          inserted_at: now,
          updated_at: now
        })

      v1_with_doc = Map.put(v1, :document, doc)
      assert {:ok, [_]} = Engine.run_for_canonical(v1_with_doc)

      original_je =
        JournalEntry
        |> Ash.Query.filter(canonical_document_version_id == ^v1.id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      original_je = Ash.load!(original_je, :lines, tenant: tenant.id)

      v2 =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("150.00"),
          payload: Map.put(v1.payload, "total_amount", "150.00"),
          payload_hash: "hash_rev_v2",
          document_date: Date.utc_today(),
          recorded_at: DateTime.add(now, 60, :second),
          status: :pending,
          latest: true,
          parent_version_id: v1.id,
          inserted_at: now,
          updated_at: now
        })

      v2_with_doc = Map.put(v2, :document, doc)
      assert {:ok, [_]} = Engine.run_for_canonical(v2_with_doc)

      reversal_je =
        JournalEntry
        |> Ash.Query.filter(
          reverses_entry_id == ^original_je.id and
            canonical_document_version_id == ^v2.id
        )
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      reversal_je = Ash.load!(reversal_je, :lines, tenant: tenant.id)

      for {orig_line, rev_line} <- Enum.zip(original_je.lines, reversal_je.lines) do
        assert orig_line.account_code == rev_line.account_code
        assert orig_line.debit_amount == rev_line.credit_amount
        assert orig_line.credit_amount == rev_line.debit_amount
      end
    end

    test "skips superseded same-version policy runs referenced by journal entries", %{
      tenant: tenant
    } do
      source_id = "inv_terminal_#{System.unique_integer([:positive])}"

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: source_id,
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      now = DateTime.utc_now()

      version =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          payload: %{
            "invoice_id" => source_id,
            "currency" => "USD",
            "total_amount" => "100.00",
            "customer" => %{"name" => "Terminal Run Customer"},
            "lines" => [
              %{"description" => "Service", "amount" => "100.00", "line_type" => "service"}
            ]
          },
          payload_hash: "hash_terminal_#{source_id}",
          document_date: Date.utc_today(),
          recorded_at: now,
          status: :pending,
          latest: true,
          inserted_at: now,
          updated_at: now
        })

      version_with_doc = Map.put(version, :document, doc)
      assert {:ok, [{:ok, run}]} = Engine.run_for_canonical(version_with_doc)

      journal_entry = Ledger.read_one_journal_entry!(run.journal_entry_id, tenant: tenant.id)
      assert journal_entry.policy_id == run.id

      assert {:ok, superseded_run} = Workflow.supersede_policy_run(run, tenant: tenant.id)
      assert superseded_run.status == :superseded

      assert {:ok, [{:ok, :already_processed}]} = Engine.run_for_canonical(version_with_doc)

      runs =
        Workflow.list_policy_runs!(
          query: [filter: [canonical_document_version_id: version.id]],
          tenant: tenant.id
        )

      assert length(runs) == 1
      assert hd(runs).id == run.id
      assert hd(runs).status == :superseded

      assert Ledger.read_one_journal_entry!(journal_entry.id, tenant: tenant.id).policy_id ==
               run.id
    end

    test "failed same-version retry preserves single-run idempotency after success", %{
      tenant: tenant
    } do
      source_id = "inv_failed_retry_#{System.unique_integer([:positive])}"

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: source_id,
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      now = DateTime.utc_now()

      version =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          payload: %{
            "invoice_id" => source_id,
            "currency" => "USD",
            "total_amount" => "100.00",
            "customer" => %{"name" => "Failed Retry Customer"},
            "lines" => [
              %{"description" => "Service", "amount" => "100.00", "line_type" => "service"}
            ]
          },
          payload_hash: "hash_failed_retry_#{source_id}",
          document_date: Date.utc_today(),
          recorded_at: now,
          status: :pending,
          latest: true,
          inserted_at: now,
          updated_at: now
        })

      failed_run =
        Workflow.create_policy_run!(
          %{
            tenant_id: tenant.id,
            policy_id: Registry.invoice_to_journal_policy_id(),
            canonical_document_version_id: version.id,
            canonical_document_id: doc.id,
            manifest_hash: String.duplicate("0", 64),
            posting_mode: :auto_post
          },
          tenant: tenant.id
        )

      assert {:ok, running_run} = Workflow.run_policy_run(failed_run, tenant: tenant.id)

      assert {:ok, failed_run} =
               Workflow.fail_policy_run(
                 running_run,
                 %{error: %{message: "transient failure"}},
                 tenant: tenant.id
               )

      assert failed_run.status == :failed

      version_with_doc = Map.put(version, :document, doc)
      assert {:ok, [{:ok, completed_run}]} = Engine.run_for_canonical(version_with_doc)
      assert completed_run.status == :completed
      assert completed_run.id != failed_run.id

      journal_entry =
        Ledger.read_one_journal_entry!(completed_run.journal_entry_id, tenant: tenant.id)

      assert journal_entry.status == :posted

      assert {:ok, [{:ok, :already_processed}]} = Engine.run_for_canonical(version_with_doc)

      runs =
        Workflow.list_policy_runs!(
          query: [filter: [canonical_document_version_id: version.id]],
          tenant: tenant.id
        )

      assert length(runs) == 1
      assert hd(runs).id == completed_run.id
      assert hd(runs).status == :completed

      reloaded_entry = Ledger.read_one_journal_entry!(journal_entry.id, tenant: tenant.id)
      assert reloaded_entry.status == :posted

      reversals =
        JournalEntry
        |> Ash.Query.filter(reverses_entry_id == ^journal_entry.id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read!()

      assert reversals == []
    end

    test "quarantines failed same-version runs with journal entry provenance", %{
      tenant: tenant
    } do
      source_id = "inv_failed_provenance_#{System.unique_integer([:positive])}"

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: source_id,
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      now = DateTime.utc_now()

      version =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          payload: %{
            "invoice_id" => source_id,
            "currency" => "USD",
            "total_amount" => "100.00",
            "customer" => %{"name" => "Failed Provenance Customer"},
            "lines" => [
              %{"description" => "Service", "amount" => "100.00", "line_type" => "service"}
            ]
          },
          payload_hash: "hash_failed_provenance_#{source_id}",
          document_date: Date.utc_today(),
          recorded_at: now,
          status: :pending,
          latest: true,
          inserted_at: now,
          updated_at: now
        })

      version_with_doc = Map.put(version, :document, doc)
      assert {:ok, [{:ok, run}]} = Engine.run_for_canonical(version_with_doc)

      journal_entry = Ledger.read_one_journal_entry!(run.journal_entry_id, tenant: tenant.id)
      assert journal_entry.policy_id == run.id

      Repo.with_tenant(tenant.id, fn ->
        Repo.query!(
          "UPDATE policy_runs SET status = 'failed', updated_at = NOW() WHERE id = $1::uuid",
          [Ecto.UUID.dump!(run.id)]
        )
      end)

      assert {:ok, [{:error, %{type: :failed_policy_run_has_journal_entry}}]} =
               Engine.run_for_canonical(version_with_doc)

      records =
        QuarantineRecord
        |> Ash.Query.filter(
          tenant_id == ^tenant.id and reason == "policy_run_provenance_conflict"
        )
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read!()

      assert length(records) == 1

      error_details = hd(records).details["error"] || hd(records).details[:error]

      assert (error_details["type"] || error_details[:type]) ==
               "failed_policy_run_has_journal_entry"

      assert Ledger.read_one_journal_entry!(journal_entry.id, tenant: tenant.id).status == :posted
    end

    @tag :edit_as_new_version
    test "edit-as-new-version: create → post → edit → post → verify reversal and immutability", %{
      tenant: tenant
    } do
      # =================================================================
      # This test validates the "Edit-as-New-Version" pattern:
      # - Editing creates a NEW CanonicalVersion (never mutates)
      # - Prior version is immutable
      # - Policy re-evaluation happens automatically
      # - Reversals are created for posted entries
      # - latest flag is correctly managed
      # =================================================================

      # Use unique identifier to avoid test deadlocks with async tests
      unique_id = System.unique_integer([:positive])
      source_id = "inv_edit_test_#{unique_id}"

      # 1. CREATE: Document and initial version
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: source_id,
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      # Create v1 using the proper domain action (create_from_canonical)
      # This goes through ClearLatestFlag and other changes
      initial_canonical = %{
        total_amount: Decimal.new("100.00"),
        currency: "USD",
        document_date: ~D[2026-07-01],
        approval_status: :approved,
        payment_status: :unpaid
      }

      initial_payload = %{
        "invoice_id" => source_id,
        "currency" => "USD",
        "total_amount" => "100.00",
        "customer" => %{"name" => "Edit Test Customer"},
        "lines" => [
          %{"description" => "Original Service", "amount" => "100.00", "line_type" => "service"}
        ]
      }

      {:ok, v1} =
        CanonicalVersion
        |> Ash.Changeset.for_create(
          :create_from_canonical,
          %{
            tenant_id: tenant.id,
            document_id: doc.id,
            document_type: "invoice",
            canonical: initial_canonical,
            payload_map: initial_payload,
            payload_hash: "edit_test_v1_hash_#{unique_id}"
          },
          tenant: tenant.id
        )
        |> Ash.create()

      # Capture v1's original payload for immutability verification later
      original_v1_payload = v1.payload
      original_v1_total = v1.total_amount

      # 2. POST: Run policy to post v1
      v1_with_doc = Map.put(v1, :document, doc)
      assert {:ok, [ok: run1]} = Engine.run_for_canonical(v1_with_doc)
      assert run1.status == :completed

      # Verify v1's journal entry is posted
      original_je =
        JournalEntry
        |> Ash.Query.filter(canonical_document_version_id == ^v1.id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      assert original_je.status == :posted
      assert original_je.posted_at
      original_je = Ash.load!(original_je, :lines, tenant: tenant.id)

      # 3. EDIT: Create v2 as new version using domain action (NOT Repo.insert!)
      # This simulates "edit" - user modifies the invoice
      edited_canonical = %{
        total_amount: Decimal.new("150.00"),
        currency: "USD",
        document_date: ~D[2026-07-02],
        approval_status: :approved,
        payment_status: :unpaid
      }

      edited_payload = %{
        "invoice_id" => source_id,
        "currency" => "USD",
        "total_amount" => "150.00",
        "customer" => %{"name" => "Edit Test Customer"},
        "lines" => [
          %{
            "description" => "Updated Service",
            "amount" => "150.00",
            "line_type" => "service"
          }
        ]
      }

      # Create v2 with parent_version_id - this triggers ClearLatestFlag change
      {:ok, v2} =
        CanonicalVersion
        |> Ash.Changeset.for_create(
          :create_from_canonical,
          %{
            tenant_id: tenant.id,
            document_id: doc.id,
            document_type: "invoice",
            canonical: edited_canonical,
            payload_map: edited_payload,
            payload_hash: "edit_test_v2_hash_#{unique_id}",
            parent_version_id: v1.id
          },
          tenant: tenant.id
        )
        |> Ash.create()

      # 4. POST: Run policy to post v2 (should trigger reversal of v1)
      v2_with_doc = Map.put(v2, :document, doc)
      assert {:ok, [ok: run2]} = Engine.run_for_canonical(v2_with_doc)
      assert run2.status == :completed

      # =================================================================
      # 5. VERIFY: All edit-as-new-version invariants
      # =================================================================

      # 5a. IMMUTABILITY: v1's payload must be unchanged
      v1_reloaded =
        CanonicalVersion
        |> Ash.Query.filter(id == ^v1.id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      assert v1_reloaded.payload == original_v1_payload,
             "Original version payload was mutated - violates immutability!"

      assert Decimal.equal?(v1_reloaded.total_amount, original_v1_total),
             "Original version total_amount was mutated - violates immutability!"

      # 5b. LATEST FLAG: Only v2 should have latest = true
      assert v1_reloaded.latest == false, "v1 should not be latest after edit"

      v2_reloaded =
        CanonicalVersion
        |> Ash.Query.filter(id == ^v2.id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      assert v2_reloaded.latest == true, "v2 should be latest after edit"

      # Verify there's exactly ONE latest version for this document
      latest_count =
        CanonicalVersion
        |> Ash.Query.filter(document_id == ^doc.id and latest == true)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.count!()

      assert latest_count == 1, "Expected exactly 1 latest version, got #{latest_count}"

      # 5c. PARENT LINKAGE: v2 must reference v1 as parent
      assert v2_reloaded.parent_version_id == v1.id, "v2 should have v1 as parent"
      assert v2_reloaded.version_type == :update, "v2 should have version_type :update"

      # 5d. REVERSAL: Original JE should be reversed
      original_je_reloaded =
        JournalEntry
        |> Ash.Query.filter(id == ^original_je.id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      assert original_je_reloaded.status == :reversed,
             "Original journal entry should be marked as reversed"

      # 5e. REVERSAL ENTRY: Must exist with swapped lines
      reversal_je =
        JournalEntry
        |> Ash.Query.filter(reverses_entry_id == ^original_je.id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      assert reversal_je, "Reversal journal entry should exist"
      assert reversal_je.status == :posted, "Reversal should be posted"
      reversal_je = Ash.load!(reversal_je, :lines, tenant: tenant.id)

      # Verify lines are swapped (debit ↔ credit)
      for {orig_line, rev_line} <- Enum.zip(original_je.lines, reversal_je.lines) do
        assert orig_line.account_code == rev_line.account_code,
               "Reversal line account code mismatch"

        assert orig_line.debit_amount == rev_line.credit_amount,
               "Reversal should swap debit to credit"

        assert orig_line.credit_amount == rev_line.debit_amount,
               "Reversal should swap credit to debit"
      end

      # 5f. NEW ENTRY: v2's journal entry should be posted
      new_je =
        JournalEntry
        |> Ash.Query.filter(canonical_document_version_id == ^v2.id and is_nil(reverses_entry_id))
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read_one!()

      assert new_je.status == :posted, "New journal entry should be posted"
      new_je = Ash.load!(new_je, :lines, tenant: tenant.id)

      # Verify new amounts reflect the edited values
      ar_line = Enum.find(new_je.lines, & &1.debit_amount)

      assert Decimal.equal?(ar_line.debit_amount, Decimal.new("150.00")),
             "New JE should reflect edited amount"

      # 5g. DOCUMENT IDENTITY: Both versions point to same document
      assert v1_reloaded.document_id == doc.id
      assert v2_reloaded.document_id == doc.id

      assert v1_reloaded.document_id == v2_reloaded.document_id,
             "Both versions must belong to the same document"
    end
  end

  describe "run_for_canonical/1 - tombstone handling" do
    setup do
      tenant = tenant_fixture(with_default_chart: true)
      {:ok, tenant: tenant}
    end

    test "skips policy execution for tombstone versions", %{tenant: tenant} do
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_tombstone",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      # Create a tombstone version
      tombstone_version =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("0.00"),
          payload: %{"tombstone" => true},
          payload_hash: "tombstone_hash",
          document_date: Date.utc_today(),
          recorded_at: DateTime.utc_now(),
          status: :non_posting,
          version_type: :tombstone,
          document_status: :voided,
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        })

      tombstone_version = Map.put(tombstone_version, :document, doc)

      # Running on tombstone should reverse active JEs, not run policies
      assert {:ok, {:tombstone_reversed, _count}} = Engine.run_for_canonical(tombstone_version)

      # Verify no PolicyRun was created
      runs =
        Workflow.list_policy_runs!(
          query: [filter: [canonical_document_version_id: tombstone_version.id]],
          tenant: tenant.id
        )

      assert runs == []
    end

    test "handles string tombstone version_type", %{tenant: tenant} do
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_tombstone_str",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      now = DateTime.utc_now()

      tombstone =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          payload: %{},
          total_amount: Decimal.new(0),
          document_date: DateTime.to_date(now),
          payload_hash: Ecto.UUID.generate(),
          recorded_at: now,
          version_type: :tombstone,
          status: :non_posting,
          inserted_at: now,
          updated_at: now
        })

      assert {:ok, {:tombstone_reversed, 0}} =
               Engine.run_for_canonical(%{tombstone | version_type: "tombstone"})

      assert {:error, :void_version_missing} =
               Engine.run_for_canonical(%{tombstone | id: Ecto.UUID.generate()})
    end
  end

  describe "replay_policies/3" do
    setup do
      tenant = tenant_fixture(with_default_chart: true)
      {:ok, tenant: tenant}
    end

    test "replays policies on specified versions", %{tenant: tenant} do
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_replay",
            document_type: "invoice",
            currency: "USD",
            total_amount: "200.00"
          },
          tenant: tenant.id
        )

      payload = %{
        "invoice_id" => "inv_replay",
        "currency" => "USD",
        "total_amount" => "200.00",
        "customer" => %{"name" => "Replay Customer"},
        "lines" => [
          %{"description" => "Service", "amount" => "200.00", "line_type" => "service"}
        ]
      }

      version =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("200.00"),
          payload: payload,
          payload_hash: "replay_hash",
          document_date: Date.utc_today(),
          recorded_at: DateTime.utc_now(),
          status: :pending,
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        })

      {:ok, result} = Engine.replay_policies(tenant.id, [version.id])

      assert result.summary.total_versions == 1
      assert result.summary.success == 1 || result.summary.dry_run_success == 0
    end

    test "dry_run mode returns what would be created without persisting", %{tenant: tenant} do
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_dryrun",
            document_type: "invoice",
            currency: "USD",
            total_amount: "300.00"
          },
          tenant: tenant.id
        )

      payload = %{
        "invoice_id" => "inv_dryrun",
        "currency" => "USD",
        "total_amount" => "300.00",
        "customer" => %{"name" => "Dry Run Customer"},
        "lines" => [
          %{"description" => "Service", "amount" => "300.00", "line_type" => "service"}
        ]
      }

      version =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("300.00"),
          payload: payload,
          payload_hash: "dryrun_hash",
          document_date: Date.utc_today(),
          recorded_at: DateTime.utc_now(),
          status: :pending,
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        })

      {:ok, result} = Engine.replay_policies(tenant.id, [version.id], dry_run: true)

      assert result.summary.dry_run_success == 1
      assert result.summary.success == 0

      # Verify no PolicyRun was created
      runs =
        Workflow.list_policy_runs!(
          query: [filter: [canonical_document_version_id: version.id]],
          tenant: tenant.id
        )

      assert runs == []

      # Check that would_create data is present
      version_result = hd(result.results)
      policy_result = hd(version_result.policy_results)
      assert policy_result.status == :dry_run_success
      assert policy_result.would_create.line_count == 2
    end

    test "force replay reverses and recreates already completed versions", %{tenant: tenant} do
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_force",
            document_type: "invoice",
            currency: "USD",
            total_amount: "400.00"
          },
          tenant: tenant.id
        )

      payload = %{
        "invoice_id" => "inv_force",
        "currency" => "USD",
        "total_amount" => "400.00",
        "customer" => %{"name" => "Force Test"},
        "lines" => [
          %{"description" => "Service", "amount" => "400.00", "line_type" => "service"}
        ]
      }

      version =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("400.00"),
          payload: payload,
          payload_hash: "force_hash",
          document_date: Date.utc_today(),
          recorded_at: DateTime.utc_now(),
          status: :pending,
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        })

      # First run should succeed
      {:ok, result} = Engine.replay_policies(tenant.id, [version.id])
      assert result.summary.success == 1

      original_run_id =
        result.results |> hd() |> Map.fetch!(:policy_results) |> hd() |> Map.fetch!(:run_id)

      original_run = Ash.get!(PolicyRun, original_run_id, tenant: tenant.id, authorize?: false)

      original_entry =
        Ledger.read_one_journal_entry!(original_run.journal_entry_id, tenant: tenant.id)

      # Second run should skip (version already processed - immutable)
      {:ok, result} = Engine.replay_policies(tenant.id, [version.id])
      assert result.summary.skipped == 1

      # LedgerCI force replay exercises the normal reversal/new-run lifecycle even
      # when the immutable source version itself has not changed.
      {:ok, result} = Engine.replay_policies(tenant.id, [version.id], force: true)
      assert result.summary.success == 1
      assert result.summary.skipped == 0

      forced_run_id =
        result.results |> hd() |> Map.fetch!(:policy_results) |> hd() |> Map.fetch!(:run_id)

      refute forced_run_id == original_run_id

      assert Ash.get!(PolicyRun, original_run_id,
               tenant: tenant.id,
               authorize?: false
             ).status == :reversed

      assert Ash.get!(PolicyRun, forced_run_id,
               tenant: tenant.id,
               authorize?: false
             ).status == :completed

      assert Ledger.read_one_journal_entry!(original_entry.id, tenant: tenant.id).status ==
               :reversed

      reversals =
        JournalEntry
        |> Ash.Query.filter(reverses_entry_id == ^original_entry.id)
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      assert [%{status: :posted}] = reversals
    end

    test "skips tombstone versions during replay", %{tenant: tenant} do
      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_replay_tomb",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      tombstone =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("0.00"),
          payload: %{"tombstone" => true},
          payload_hash: "replay_tomb_hash",
          document_date: Date.utc_today(),
          recorded_at: DateTime.utc_now(),
          status: :non_posting,
          version_type: :tombstone,
          document_status: :voided,
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        })

      {:ok, result} = Engine.replay_policies(tenant.id, [tombstone.id])

      assert result.summary.skipped == 1
      version_result = hd(result.results)
      assert version_result.status == :skipped
      assert version_result.reason == :tombstone
    end

    test "handles empty version list", %{tenant: tenant} do
      {:ok, result} = Engine.replay_policies(tenant.id, [])

      assert result.summary.total_versions == 0
      assert result.results == []
    end
  end

  describe "run_for_canonical/1 - approval guard" do
    setup do
      tenant = tenant_fixture(with_default_chart: true)

      {:ok, tenant} =
        Backfill.Tenants.update_tenant(tenant, %{
          approval_settings: %{"invoice" => true}
        })

      {:ok, tenant: tenant}
    end

    defp create_invoice_version(tenant, doc, payload_extras \\ %{}) do
      unique = System.unique_integer([:positive])

      payload =
        Map.merge(
          %{
            "invoice_id" => doc.source_id,
            "currency" => "USD",
            "total_amount" => "100.00",
            "customer" => %{"name" => "Test Customer"},
            "lines" => [
              %{"description" => "Service", "amount" => "100.00", "line_type" => "service"}
            ]
          },
          payload_extras
        )

      version =
        insert_version!(%CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          document_id: doc.id,
          document_type: "invoice",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          payload: payload,
          payload_hash: "approval_guard_#{unique}",
          document_date: Date.utc_today(),
          recorded_at: DateTime.utc_now(),
          status: :pending,
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        })

      Map.put(version, :document, doc)
    end

    test "skips JE creation for draft document when approval is required", %{tenant: tenant} do
      unique = System.unique_integer([:positive])

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "inv_guard_draft_#{unique}",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      version = create_invoice_version(tenant, doc, %{"approval_status" => "draft"})

      assert {:ok, results} = Engine.run_for_canonical(version)
      assert [{:ok, :skipped_unapproved}] = results

      # No JEs should have been created
      jes =
        JournalEntry
        |> Ash.Query.filter(canonical_document_version_id == ^version.id)
        |> Ash.Query.set_tenant(tenant.id)
        |> Ash.read!()

      assert jes == []
    end

    test "skips JE creation for pending_approval document when approval is required", %{
      tenant: tenant
    } do
      unique = System.unique_integer([:positive])

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "inv_guard_pending_#{unique}",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      version =
        create_invoice_version(tenant, doc, %{"approval_status" => "pending_approval"})

      assert {:ok, results} = Engine.run_for_canonical(version)
      assert [{:ok, :skipped_unapproved}] = results
    end

    test "reports an unapproved replay as skipped instead of treating it as a policy run", %{
      tenant: tenant
    } do
      unique = System.unique_integer([:positive])

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "inv_guard_replay_#{unique}",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      version = create_invoice_version(tenant, doc, %{"approval_status" => "draft"})

      assert {:ok, replay} = Engine.replay_policies(tenant.id, [version.id])
      assert replay.summary.skipped == 1

      assert [%{policy_results: [policy_result]}] = replay.results
      assert policy_result.status == :skipped
      assert policy_result.reason == :unapproved_document
      refute Map.has_key?(policy_result, :run_id)
    end

    test "an approved invoice still needs a human to post its policy journal", %{tenant: tenant} do
      unique = System.unique_integer([:positive])

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "inv_guard_approved_#{unique}",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      version = create_invoice_version(tenant, doc, %{"approval_status" => "approved"})

      assert {:ok, results} = Engine.run_for_canonical(version)
      assert [{:ok, run}] = results
      assert run.status == :completed
      assert run.journal_entry_id

      {_, _, _, reviewer} = AccountsFixtures.admin_fixture(%{tenant: tenant})
      assert {:ok, review} = PolicyJournalApproval.review(reviewer, run.journal_entry_id)
      assert review.entry.status == :draft

      assert {:ok, posted} =
               PolicyJournalApproval.approve(reviewer, run.journal_entry_id, review.digest)

      assert posted.id == run.journal_entry_id
      assert posted.status == :posted
      assert posted.canonical_document_version_id == version.id
    end

    test "keeps the original run and one pending correction through a fourth version", %{
      tenant: tenant
    } do
      unique = System.unique_integer([:positive])

      {:ok, auto_post_tenant} =
        Backfill.Tenants.update_tenant(tenant, %{
          approval_settings: %{"invoice" => false}
        })

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "inv_carry_forward_#{unique}",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      first = create_invoice_version(auto_post_tenant, doc, %{"approval_status" => "approved"})
      assert {:ok, [{:ok, first_run}]} = Engine.run_for_canonical(first)
      original = Ledger.read_one_journal_entry!(first_run.journal_entry_id, tenant: tenant.id)
      assert original.status == :posted

      {:ok, approval_tenant} =
        Backfill.Tenants.update_tenant(auto_post_tenant, %{
          approval_settings: %{"invoice" => true}
        })

      {corrections, fourth} =
        Enum.map_reduce(2..4, first, fn revision, previous ->
          Repo.with_tenant(tenant.id, fn ->
            assert {1, _} =
                     Repo.update_all(where(CanonicalVersion, id: ^previous.id),
                       set: [latest: false]
                     )
          end)

          version =
            create_invoice_version(approval_tenant, doc, %{
              "approval_status" => "approved",
              "memo" => "Revision #{revision}"
            })

          assert {:ok, [{:ok, run}]} = Engine.run_for_canonical(version)
          pending = Ledger.read_one_journal_entry!(original.id, tenant: tenant.id)
          assert pending.status == :pending_reversal
          assert is_binary(pending.approval_set_id)
          {{run, pending.approval_set_id}, version}
        end)

      assert {:ok, [{:ok, :already_processed}]} = Engine.run_for_canonical(first)

      assert Ash.get!(PolicyRun, first_run.id, tenant: tenant.id, authorize?: false).status ==
               :pending_reversal

      assert length(Enum.uniq_by(corrections, &elem(&1, 1))) == 3

      for {run, group} <- Enum.take(corrections, 2) do
        assert Ash.get!(PolicyRun, run.id, tenant: tenant.id, authorize?: false).status ==
                 :superseded

        obsolete =
          JournalEntry
          |> Ash.Query.filter(approval_set_id == ^group)
          |> Ash.read!(tenant: tenant.id, authorize?: false)

        assert length(obsolete) == 2
        assert Enum.all?(obsolete, &(&1.status == :superseded))
      end

      {latest_run, group} = List.last(corrections)
      assert latest_run.status == :completed

      drafts =
        JournalEntry
        |> Ash.Query.filter(canonical_document_id == ^doc.id and status == :draft)
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      assert length(drafts) == 2

      assert Enum.all?(
               drafts,
               &(&1.approval_set_id == group and &1.canonical_document_version_id == fourth.id)
             )

      assert Enum.any?(
               drafts,
               &(&1.reverses_entry_id == original.id and &1.policy_id == first_run.id)
             )

      assert Enum.any?(drafts, &(&1.id == latest_run.journal_entry_id))
    end

    test "creates JE for draft document when approval is NOT required" do
      # Separate tenant with no approval settings (default auto_post)
      no_approval_tenant = tenant_fixture(with_default_chart: true)
      unique = System.unique_integer([:positive])

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: no_approval_tenant.id,
            source_system: "manual",
            source_id: "inv_guard_no_req_#{unique}",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: no_approval_tenant.id
        )

      version = create_invoice_version(no_approval_tenant, doc, %{"approval_status" => "draft"})

      assert {:ok, results} = Engine.run_for_canonical(version)
      assert [{:ok, run}] = results
      assert run.status == :completed
    end

    test "creates JE when payload has no approval_status key (backward compat)", %{
      tenant: tenant
    } do
      unique = System.unique_integer([:positive])

      {:ok, doc} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "stripe",
            source_id: "inv_guard_legacy_#{unique}",
            document_type: "invoice",
            currency: "USD",
            total_amount: "100.00"
          },
          tenant: tenant.id
        )

      # Payload with no approval_status or status key — guard should not trigger
      version = create_invoice_version(tenant, doc)

      assert {:ok, results} = Engine.run_for_canonical(version)
      assert [{:ok, run}] = results
      assert run.status == :completed
    end
  end

  describe "state-transition error handling" do
    setup do
      tenant = tenant_fixture(with_default_chart: true)
      Backfill.Repo.put_tenant(tenant.id)
      {:ok, tenant: tenant}
    end

    test "journal entry transition helper returns Ash errors", %{tenant: tenant} do
      {:ok, draft_entry} =
        Ledger.create_journal_entry(
          %{
            tenant_id: tenant.id,
            entry_date: Date.utc_today(),
            entry_number: "JE-TRANSITION-#{System.unique_integer([:positive])}",
            status: :draft
          },
          tenant: tenant.id
        )

      assert {:error, reason} =
               Engine.transition_helper_for_test(
                 :mark_journal_entry_reversed,
                 draft_entry,
                 tenant.id
               )

      assert inspect(reason) =~ "can only reverse posted or pending reversal journal entries"

      reloaded = Ledger.read_one_journal_entry!(draft_entry.id, tenant: tenant.id)
      assert reloaded.status == :draft
    end
  end

  defp insert_version!(%CanonicalVersion{} = version) do
    Repo.with_tenant(version.tenant_id, fn -> Repo.insert!(version) end)
  end
end
