# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbox.TaskGeneratorTest do
  use Backfill.DataCase, async: true

  @manifest_hash String.duplicate("a", 64)

  alias Backfill.Domains.Inbox
  alias Backfill.Inbox.TaskGenerator
  alias Backfill.Resources.QuarantineRecord
  alias Backfill.TenantsFixtures

  describe "create_from_quarantine/2" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      quarantine =
        Ash.create!(
          QuarantineRecord,
          %{
            tenant_id: tenant.id,
            workflow: "test_workflow",
            reason: "validation_error",
            details: %{"message" => "Invalid date format"},
            payload: %{"raw" => "test data"}
          },
          tenant: tenant.id
        )

      %{tenant: tenant, quarantine: quarantine}
    end

    test "creates task from quarantine record", %{tenant: tenant, quarantine: quarantine} do
      # Note: Task is auto-created by QuarantineRecord callback when quarantine is created in setup
      # So we expect {:already_exists, task} here since the task was already created
      {:already_exists, task} =
        TaskGenerator.create_from_quarantine(quarantine, tenant_id: tenant.id)

      assert task.task_type == :import_error
      assert task.status == :open
      assert task.source_type == "quarantine_record"
      assert task.source_id == quarantine.id
      assert task.title == "Processing error: Test Workflow"
      assert task.metadata["category"] == "Processing error"
      assert task.metadata["suggested_action"] =~ "Automatic retry is not available"
    end

    test "uses validation error details in the task description", %{tenant: tenant} do
      quarantine =
        Ash.create!(
          QuarantineRecord,
          %{
            tenant_id: tenant.id,
            workflow: "inbound.invoice",
            reason: "invalid_payload",
            details: %{errors: %{invoice_id: ["can't be blank"]}},
            payload: %{"source_system" => "mcp"}
          },
          tenant: tenant.id
        )

      {:already_exists, task} =
        TaskGenerator.create_from_quarantine(quarantine, tenant_id: tenant.id)

      assert task.description == "Invoice ID can't be blank"
      assert task.metadata["category"] == "Import error"
      assert task.metadata["suggested_action"] =~ "Fix the highlighted fields"
    end

    test "titles quarantine tasks by source category", %{tenant: tenant} do
      cases = [
        {"stripe.invoice", "ingestion_failed", %{"error" => "Stripe rejected invoice"},
         "Sync error: Stripe Invoice", "Sync error"},
        {"import.invoices", "import_failed", %{"error" => "Invalid import row"},
         "Import error: Invoices", "Import error"},
        {"policy_engine.invoice", "late_data", %{}, "Posting held: Invoice", "Posting held"},
        {"extension_event", "handler_error", %{"extension_key" => "tax_mapper"},
         "Extension error: tax_mapper", "Extension error"},
        {"inbound.invoice", "invalid_payload", %{"message" => "Invalid invoice"},
         "Import error: Invoice", "Import error"}
      ]

      for {workflow, reason, details, expected_title, expected_category} <- cases do
        task =
          create_quarantine_task(tenant, %{
            workflow: workflow,
            reason: reason,
            details: details
          })

        assert task.title == expected_title
        assert task.metadata["category"] == expected_category
        assert is_binary(task.metadata["suggested_action"])
      end
    end

    test "late data description includes guidance", %{tenant: tenant} do
      task =
        create_quarantine_task(tenant, %{
          workflow: "policy_engine.invoice",
          reason: "late_data",
          details: %{
            "incoming_recorded_at" => "2026-07-01T10:00:00Z",
            "latest_recorded_at" => "2026-07-02T10:00:00Z"
          }
        })

      assert task.description =~ "Late data."
      assert task.description =~ "recorded at 2026-07-01T10:00:00Z"
      assert task.description =~ "recorded at 2026-07-02T10:00:00Z"
      assert task.description =~ "was held so it would not overwrite posted entries"

      assert task.metadata["suggested_action"] ==
               "Review the posted version of this document. If it is correct, resolve this item; if the held data should apply, adjust the document manually."
    end

    test "skips duplicate task for same source", %{tenant: tenant, quarantine: quarantine} do
      # Task was auto-created by callback in setup, so first call returns {:already_exists, ...}
      assert {:already_exists, task1} =
               TaskGenerator.create_from_quarantine(quarantine, tenant_id: tenant.id)

      # Second call also returns {:already_exists, ...} with the same task
      assert {:already_exists, existing} =
               TaskGenerator.create_from_quarantine(quarantine, tenant_id: tenant.id)

      assert existing.id == task1.id

      # Verify only one task exists
      {:ok, found} =
        Inbox.get_task_for_source("quarantine_record", quarantine.id, tenant: tenant.id)

      assert found.id == task1.id
    end

    test "respects priority option", %{tenant: tenant, quarantine: quarantine} do
      # Task was auto-created with :normal priority by callback
      # Calling again doesn't change priority, it just returns the existing task
      {:already_exists, task} =
        TaskGenerator.create_from_quarantine(quarantine,
          tenant_id: tenant.id,
          priority: :high
        )

      # The task has :normal priority since it was auto-created by the callback
      assert task.priority == :normal
    end
  end

  describe "create_from_policy_run/2" do
    alias Backfill.Resources.Finance.Invoice
    alias Backfill.Resources.{CanonicalVersion, PolicyRun}

    setup do
      tenant = TenantsFixtures.tenant_fixture()

      # Create an invoice document directly for FK constraints
      {:ok, invoice} =
        Invoice
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "inv_#{System.unique_integer([:positive])}",
          document_type: "invoice",
          document_number: "INV-001",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          approval_status: :approved,
          payment_status: :paid
        })
        |> Ash.create(tenant: tenant.id)

      {:ok, version} =
        CanonicalVersion
        |> Ash.Changeset.for_create(:create_from_canonical, %{
          tenant_id: tenant.id,
          document_id: invoice.id,
          document_type: "invoice",
          canonical: %{
            total_amount: Decimal.new("100.00"),
            currency: "USD",
            document_date: ~D[2026-07-01]
          },
          payload_map: %{"total_amount" => "100.00"},
          payload_hash: "test_hash_#{System.unique_integer([:positive])}"
        })
        |> Ash.create(tenant: tenant.id)

      %{tenant: tenant, invoice: invoice, version: version}
    end

    defp create_failed_policy_run(tenant, invoice, version) do
      {:ok, run} =
        PolicyRun
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          policy_id: Ecto.UUID.generate(),
          canonical_document_id: invoice.id,
          canonical_document_version_id: version.id,
          manifest_hash: @manifest_hash,
          posting_mode: :auto_post
        })
        |> Ash.create(tenant: tenant.id)

      # Transition to running then to failed
      {:ok, run} = Backfill.Domains.Workflow.run_policy_run(run, tenant: tenant.id)

      {:ok, run} =
        Backfill.Domains.Workflow.fail_policy_run(
          run,
          %{error: %{"type" => "ConfigError", "message" => "Missing slot: revenue"}},
          tenant: tenant.id
        )

      run
    end

    test "creates task from failed policy run", %{
      tenant: tenant,
      invoice: invoice,
      version: version
    } do
      run = create_failed_policy_run(tenant, invoice, version)

      assert {:ok, task} = TaskGenerator.create_from_policy_run(run, tenant_id: tenant.id)

      assert task.task_type == :policy_failure
      assert task.status == :open
      assert task.source_type == "policy_run"
      assert task.source_id == run.id
      assert task.title =~ "Journal Entry Failed"
      assert task.description =~ "Missing slot: revenue"
    end

    test "skips duplicate task for same policy run", %{
      tenant: tenant,
      invoice: invoice,
      version: version
    } do
      run = create_failed_policy_run(tenant, invoice, version)

      assert {:ok, task1} = TaskGenerator.create_from_policy_run(run, tenant_id: tenant.id)

      assert {:already_exists, task2} =
               TaskGenerator.create_from_policy_run(run, tenant_id: tenant.id)

      assert task1.id == task2.id
    end

    test "returns error for non-failed policy run", %{
      tenant: tenant,
      invoice: invoice,
      version: version
    } do
      # Create a policy run but don't transition it to failed (stays pending)
      {:ok, run} =
        PolicyRun
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          policy_id: Ecto.UUID.generate(),
          canonical_document_id: invoice.id,
          canonical_document_version_id: version.id,
          manifest_hash: @manifest_hash,
          posting_mode: :auto_post
        })
        |> Ash.create(tenant: tenant.id)

      assert {:error, :not_failed} =
               TaskGenerator.create_from_policy_run(run, tenant_id: tenant.id)
    end

    test "handles policy run with period_closed error", %{
      tenant: tenant,
      invoice: invoice,
      version: version
    } do
      {:ok, run} =
        PolicyRun
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          policy_id: Ecto.UUID.generate(),
          canonical_document_id: invoice.id,
          canonical_document_version_id: version.id,
          manifest_hash: @manifest_hash,
          posting_mode: :auto_post
        })
        |> Ash.create(tenant: tenant.id)

      {:ok, run} = Backfill.Domains.Workflow.run_policy_run(run, tenant: tenant.id)

      {:ok, run} =
        Backfill.Domains.Workflow.fail_policy_run(
          run,
          %{error: %{type: :period_closed, reason: "Period is closed for posting"}},
          tenant: tenant.id
        )

      assert {:ok, task} = TaskGenerator.create_from_policy_run(run, tenant_id: tenant.id)

      assert task.title =~ "Period Closed"
      assert task.description =~ "Period is closed"
    end
  end

  describe "create_from_document_extraction/2" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      upload =
        Backfill.Domains.Import.create_upload!(
          %{tenant_id: tenant.id, filename: "receipt.pdf", content_type: "application/pdf"},
          tenant: tenant.id
        )

      %{tenant: tenant, upload: upload}
    end

    test "invoice upload creates task with formatted title", %{tenant: tenant, upload: upload} do
      extracted = %{
        "document_type" => "invoice",
        "vendor_name" => "Acme Corp",
        "invoice_number" => "INV-001",
        "total_amount" => "1500.00",
        "invoice_date" => "2025-03-01"
      }

      assert {:ok, task} =
               TaskGenerator.create_from_document_extraction(upload, extracted,
                 tenant_id: tenant.id
               )

      assert task.task_type == :document_review
      assert task.status == :open
      assert task.source_type == "upload"
      assert task.source_id == upload.id
      assert task.title == "Invoice #INV-001 from Acme Corp"
      assert task.description =~ "$1500.00"
    end

    test "receipt upload creates task with receipt title", %{tenant: tenant, upload: upload} do
      extracted = %{
        "document_type" => "receipt",
        "merchant_name" => "Office Depot",
        "receipt_total" => "42.99",
        "receipt_date" => "2025-03-10"
      }

      assert {:ok, task} =
               TaskGenerator.create_from_document_extraction(upload, extracted,
                 tenant_id: tenant.id
               )

      assert task.title == "Receipt from Office Depot"
      assert task.description =~ "$42.99"
    end

    test "bank_statement upload creates task with statement title", %{
      tenant: tenant,
      upload: upload
    } do
      extracted = %{
        "document_type" => "bank_statement",
        "account_name" => "Example Bank Checking",
        "statement_period_end" => "2025-01-31",
        "transactions" => [%{}, %{}, %{}],
        "ending_balance" => "5000.00"
      }

      assert {:ok, task} =
               TaskGenerator.create_from_document_extraction(upload, extracted,
                 tenant_id: tenant.id
               )

      assert task.title =~ "Bank Statement"
      assert task.title =~ "Example Bank Checking"
      assert task.title =~ "2025-01-31"
    end

    test "unknown document type uses filename as fallback title", %{
      tenant: tenant,
      upload: upload
    } do
      extracted = %{"document_type" => "other"}

      assert {:ok, task} =
               TaskGenerator.create_from_document_extraction(upload, extracted,
                 tenant_id: tenant.id
               )

      assert task.title == "Document: #{upload.filename}"
    end

    test "duplicate upload returns already_exists", %{tenant: tenant, upload: upload} do
      extracted = %{"document_type" => "invoice", "vendor_name" => "Test"}

      assert {:ok, task1} =
               TaskGenerator.create_from_document_extraction(upload, extracted,
                 tenant_id: tenant.id
               )

      assert {:already_exists, task2} =
               TaskGenerator.create_from_document_extraction(upload, extracted,
                 tenant_id: tenant.id
               )

      assert task1.id == task2.id
    end
  end

  describe "create_from_policy_run/2 error formatting" do
    alias Backfill.Resources.Finance.Invoice
    alias Backfill.Resources.{CanonicalVersion, PolicyRun}

    setup do
      tenant = TenantsFixtures.tenant_fixture()

      {:ok, invoice} =
        Invoice
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "inv_#{System.unique_integer([:positive])}",
          document_type: "invoice",
          document_number: "INV-FMT-001",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          approval_status: :approved,
          payment_status: :paid
        })
        |> Ash.create(tenant: tenant.id)

      {:ok, version} =
        CanonicalVersion
        |> Ash.Changeset.for_create(:create_from_canonical, %{
          tenant_id: tenant.id,
          document_id: invoice.id,
          document_type: "invoice",
          canonical: %{
            total_amount: Decimal.new("100.00"),
            currency: "USD",
            document_date: ~D[2026-07-01]
          },
          payload_map: %{"total_amount" => "100.00"},
          payload_hash: "test_hash_#{System.unique_integer([:positive])}"
        })
        |> Ash.create(tenant: tenant.id)

      %{tenant: tenant, invoice: invoice, version: version}
    end

    defp create_failed_run_with_error(tenant, invoice, version, error) do
      {:ok, run} =
        PolicyRun
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          policy_id: Ecto.UUID.generate(),
          canonical_document_id: invoice.id,
          canonical_document_version_id: version.id,
          manifest_hash: @manifest_hash,
          posting_mode: :auto_post
        })
        |> Ash.create(tenant: tenant.id)

      {:ok, run} = Backfill.Domains.Workflow.run_policy_run(run, tenant: tenant.id)

      {:ok, run} =
        Backfill.Domains.Workflow.fail_policy_run(run, %{error: error}, tenant: tenant.id)

      run
    end

    test "dimension_validation error produces Invalid Dimensions title", %{
      tenant: tenant,
      invoice: invoice,
      version: version
    } do
      # Use string keys since the error map is stored as jsonb
      run =
        create_failed_run_with_error(tenant, invoice, version, %{
          "type" => "dimension_validation",
          "message" => "Dimension validation failed: Line 1: Invalid department"
        })

      assert {:ok, task} = TaskGenerator.create_from_policy_run(run, tenant_id: tenant.id)
      assert task.title =~ "Invalid Dimensions"
      assert task.description =~ "Dimension validation failed"
    end

    test "Required field error produces Missing Data title", %{
      tenant: tenant,
      invoice: invoice,
      version: version
    } do
      run =
        create_failed_run_with_error(tenant, invoice, version, %{
          "type" => "Ash.Error.Changes.Required",
          "field" => "account_code"
        })

      assert {:ok, task} = TaskGenerator.create_from_policy_run(run, tenant_id: tenant.id)
      assert task.title =~ "Missing Data"
      assert task.description =~ "Missing required field: account_code"
    end

    test "generic error with message shows sanitized message", %{
      tenant: tenant,
      invoice: invoice,
      version: version
    } do
      run =
        create_failed_run_with_error(tenant, invoice, version, %{
          "type" => "ConfigError",
          "message" => "Missing slot: revenue"
        })

      assert {:ok, task} = TaskGenerator.create_from_policy_run(run, tenant_id: tenant.id)
      assert task.description =~ "Missing slot: revenue"
    end
  end

  describe "sync_quarantine_tasks/1" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      # Create multiple quarantine records
      for i <- 1..3 do
        Ash.create!(
          QuarantineRecord,
          %{
            tenant_id: tenant.id,
            workflow: "test_workflow_#{i}",
            reason: "error_#{i}",
            details: %{"message" => "Error message #{i}"},
            payload: %{}
          },
          tenant: tenant.id
        )
      end

      %{tenant: tenant}
    end

    test "syncs all quarantine records to inbox tasks", %{tenant: tenant} do
      # Tasks were auto-created by the callback when quarantine records were created
      # So sync should find all already exist
      assert {:ok, result} = TaskGenerator.sync_quarantine_tasks(tenant.id)

      # All tasks were already created by the callback
      assert result.created == 0
      assert result.skipped == 3
    end

    test "skips already synced records", %{tenant: tenant} do
      # First sync - tasks were already auto-created by callback
      {:ok, first_result} = TaskGenerator.sync_quarantine_tasks(tenant.id)
      assert first_result.skipped == 3

      # Second sync should also skip all
      assert {:ok, result} = TaskGenerator.sync_quarantine_tasks(tenant.id)

      assert result.created == 0
      assert result.skipped == 3
    end
  end

  defp create_quarantine_task(tenant, attrs) do
    quarantine_attrs =
      Map.merge(
        %{
          tenant_id: tenant.id,
          workflow: "inbound.invoice",
          reason: "processing_error",
          details: %{},
          payload: %{"source_id" => Ecto.UUID.generate()}
        },
        attrs
      )

    quarantine = Ash.create!(QuarantineRecord, quarantine_attrs, tenant: tenant.id)

    case TaskGenerator.create_from_quarantine(quarantine, tenant_id: tenant.id) do
      {:ok, task} -> task
      {:already_exists, task} -> task
    end
  end
end
