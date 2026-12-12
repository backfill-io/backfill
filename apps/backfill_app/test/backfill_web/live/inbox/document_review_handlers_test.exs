# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.DocumentReviewHandlersTest do
  use Backfill.DataCase, async: true

  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.DocumentExtractionEvidence
  alias Backfill.Domains.Banking
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Import
  alias Backfill.Domains.Inbox
  alias Backfill.Domains.Ledger
  alias Backfill.Inbox.TaskGenerator
  alias Backfill.LedgerCI.CanonicalJSON
  alias Backfill.Resources.CanonicalMutation
  alias Backfill.Resources.Finance.{Account, Expense, Invoice}
  alias Backfill.Storage
  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords
  alias BackfillWeb.InboxLive.DocumentReviewHandlers

  describe "line grid handlers" do
    test "toggles inbox document-review line columns" do
      socket = socket(%{line_visible_columns: ~w(item_id description quantity rate amount)})

      assert {:noreply, updated} =
               DocumentReviewHandlers.handle_toggle_line_column(
                 %{"key" => "tax_amount"},
                 socket
               )

      assert "tax_amount" in updated.assigns.line_visible_columns

      assert {:noreply, updated} =
               DocumentReviewHandlers.handle_toggle_line_column(
                 %{"key" => "tax_amount"},
                 updated
               )

      refute "tax_amount" in updated.assigns.line_visible_columns
    end

    test "line item selection applies item fields and syncs document form" do
      socket =
        socket(%{
          items: [
            %{
              id: "item_1",
              name: "Consulting",
              description: "Consulting services",
              revenue_account_id: "acct_revenue"
            }
          ],
          line_items: [%{"item_id" => nil, "description" => "", "quantity" => "1", "rate" => ""}]
        })

      assert {:noreply, updated} =
               DocumentReviewHandlers.handle_line_item_selected(
                 %{"index" => "0", "item_id" => "item_1"},
                 socket
               )

      assert [line | _trailing] = updated.assigns.line_items
      assert line["item_id"] == "item_1"
      assert line["account_id"] == "acct_revenue"
      assert line["description"] == "Consulting services"
      assert updated.assigns.document_form["line_items"] == updated.assigns.line_items
    end

    test "line item selection accepts string-keyed items" do
      socket =
        socket(%{
          items: [
            %{
              "id" => "item_1",
              "name" => "Support",
              "description" => "Support retainer",
              "revenue_account_id" => "acct_support"
            }
          ],
          line_items: [%{"item_id" => nil, "description" => "", "quantity" => "1", "rate" => ""}]
        })

      assert {:noreply, updated} =
               DocumentReviewHandlers.handle_line_item_selected(
                 %{"index" => "0", "item_id" => "item_1"},
                 socket
               )

      assert [line | _trailing] = updated.assigns.line_items
      assert line["item_id"] == "item_1"
      assert line["account_id"] == "acct_support"
      assert line["description"] == "Support retainer"
    end

    test "line item clear removes item and account and syncs document form" do
      socket =
        socket(%{
          line_items: [
            %{
              "item_id" => "item_1",
              "account_id" => "acct_revenue",
              "description" => "Manual description",
              "quantity" => "1",
              "rate" => "10.00"
            }
          ]
        })

      assert {:noreply, updated} =
               DocumentReviewHandlers.handle_line_item_selected(
                 %{"index" => "0", "item_id" => ""},
                 socket
               )

      assert [line] = updated.assigns.line_items
      assert is_nil(line["item_id"])
      assert is_nil(line["account_id"])
      assert line["description"] == "Manual description"
      assert updated.assigns.document_form["line_items"] == updated.assigns.line_items
    end

    test "quantity edits recalculate the targeted line amount" do
      socket =
        socket(%{
          document_form: %{
            "line_items" => [
              %{
                "description" => "Consulting",
                "quantity" => "1",
                "rate" => "50.00",
                "amount" => "50.00"
              }
            ]
          },
          line_items: [
            %{
              "description" => "Consulting",
              "quantity" => "1",
              "rate" => "50.00",
              "amount" => "50.00"
            }
          ]
        })

      assert {:noreply, updated} =
               DocumentReviewHandlers.handle_form_change(
                 %{
                   "_target" => ["lines", "0", "quantity"],
                   "lines" => %{
                     "0" => %{
                       "description" => "Consulting",
                       "quantity" => "2",
                       "rate" => "50.00",
                       "amount" => "50.00"
                     }
                   }
                 },
                 socket
               )

      assert [%{"amount" => "100.00"}] = updated.assigns.line_items
      assert updated.assigns.document_form["line_items"] == updated.assigns.line_items
    end
  end

  describe "authenticated approval boundary" do
    test "keeps invoice and expense approvals visible and delegates exact authority" do
      handlers = source("document_review_handlers.ex")
      review = source("document_review.ex")

      assert handlers =~ "alias Backfill.Inbox.DocumentApproval"
      assert handlers =~ "DocumentApproval.approve("
      assert handlers =~ "actor = socket.assigns.actor"
      assert handlers =~ ~s|Ecto.UUID.cast(&1["account_id"])|
      assert handlers =~ "Select an account for every invoice line before approval"
      assert handlers =~ "request_id: socket.assigns[:inbox_request_id]"
      assert handlers =~ "session_digest: socket.assigns[:inbox_session_digest]"
      assert handlers =~ ~s|if params["task_id"] == task.id|
      refute handlers =~ "InvoiceWorkflow"
      refute handlers =~ "ExpenseWorkflow"

      assert review =~ ~s(name="action" value="create_invoice")
      assert review =~ ~s(name="action" value="create_expense")
    end

    test "inbox route remains in the authenticated live session" do
      router =
        __DIR__
        |> Path.join("../../../../lib/backfill_web/router.ex")
        |> Path.expand()
        |> File.read!()

      assert router =~ "live_session :authenticated"
      assert router =~ "{BackfillWeb.Live.UserAuthHooks, :require_auth}"
      assert router =~ ~s|live("/inbox", InboxLive, :index)|
    end

    test "create_invoice submits ordered UUID authority through the registered writer" do
      tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      {user, _tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
      actor = Actor.new(user, tenant, tenant_user)
      revenue_account = account_by_slot!(tenant, "revenue")

      {:ok, second_revenue_account} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "document_review_test",
            source_id: "review-revenue-#{Ecto.UUID.generate()}",
            name: "Document Review Revenue",
            type: "revenue",
            active: true
          },
          tenant: tenant.id,
          actor: actor
        )

      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "document_review_test",
              "source_id" => "review-customer-#{Ecto.UUID.generate()}",
              "name" => "Handler Review Customer"
            }
          },
          tenant: tenant.id,
          actor: actor
        )

      # The extracted total includes tax the reviewed lines don't carry; the
      # invoice must be saved for the reviewed lines total.
      {task, upload} =
        document_task!(tenant, %{
          "document_type" => "invoice",
          "invoice_number" => "HANDLER-INV-1",
          "invoice_date" => "2026-07-31",
          "currency" => "USD",
          "total_amount" => "45.00",
          "line_items" => [
            %{"description" => "First", "amount" => "17.00"},
            %{"description" => "Second", "amount" => "25.00"}
          ]
        })

      request_id = "handler-invoice-#{Ecto.UUID.generate()}"
      session_digest = String.duplicate("a", 64)

      socket =
        socket(%{
          tenant: tenant,
          current_user: user,
          actor: actor,
          detail: task,
          selected_customer: customer,
          inbox_request_id: request_id,
          inbox_session_digest: session_digest
        })

      params = %{
        "action" => "create_invoice",
        "task_id" => task.id,
        "invoice_number" => "HANDLER-INV-1",
        "invoice_date" => "2026-07-31",
        "currency" => "USD",
        "lines" => %{
          "1" => %{
            "line_key" => "handler-line-2",
            "description" => "Second",
            "quantity" => "1",
            "rate" => "25.00",
            "amount" => "25.00",
            "account_id" => second_revenue_account.id
          },
          "0" => %{
            "line_key" => "handler-line-1",
            "description" => "First",
            "quantity" => "1",
            "rate" => "17.00",
            "amount" => "17.00",
            "account_id" => revenue_account.id
          }
        }
      }

      assert {:noreply, _updated} = DocumentReviewHandlers.handle_approve(params, socket)
      assert_receive :reload_and_advance

      invoice =
        TenantRecords.one!(
          tenant.id,
          from(row in Invoice,
            where: row.source_id == ^"document-review:#{task.id}:invoice"
          )
        )

      mutation =
        TenantRecords.one!(
          tenant.id,
          from(row in CanonicalMutation,
            where: row.document_id == ^invoice.id
          )
        )

      evidence = mutation.command["source_evidence"]
      input = mutation.command["input_payload"]

      assert mutation.read_set["source_evidence"] == evidence
      assert evidence["state"]["reviewed_payload_digest"] == CanonicalJSON.sha256(input)

      assert Enum.map(input["lines"], &{&1["line_key"], &1["account_id"]}) == [
               {"handler-line-1", revenue_account.id},
               {"handler-line-2", second_revenue_account.id}
             ]

      assert evidence["state"]["authoritative_reads"]["lines"] == [
               %{
                 "ordinal" => 0,
                 "line_key" => "handler-line-1",
                 "account_id" => revenue_account.id
               },
               %{
                 "ordinal" => 1,
                 "line_key" => "handler-line-2",
                 "account_id" => second_revenue_account.id
               }
             ]

      assert evidence["state"]["authoritative_reads"]["account_ids"] ==
               Enum.sort([revenue_account.id, second_revenue_account.id])

      assert get_in(evidence, ["state", "authoritative_reads", "customer", "record", "id"]) ==
               customer.id

      assert evidence["state"]["actor"] == %{
               "tenant_id" => tenant.id,
               "user_id" => user.id,
               "tenant_user_id" => tenant_user.id,
               "membership_role" => Atom.to_string(actor.role),
               "membership_status" => Atom.to_string(tenant_user.invite_status),
               "request_id" => request_id,
               "session_digest" => session_digest
             }

      resolved = Inbox.get_task!(task.id, tenant: tenant.id, actor: actor)
      assert resolved.status == :resolved
      assert resolved.resolved_by_id == user.id

      assert get_in(resolved.metadata, [
               "document_approval_completion",
               "state",
               "document_id"
             ]) == invoice.id

      assert Decimal.equal?(invoice.total_amount, Decimal.new("42.00"))
      assert invoice.attachment_filename == upload.filename
      assert invoice.attachment_content_type == upload.content_type

      assert Storage.get_attachment(invoice.attachment_storage_path) ==
               {:ok, File.read!(upload.storage_path)}
    end

    test "create_invoice shows a readable message when extraction evidence fails" do
      tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      {user, _tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
      actor = Actor.new(user, tenant, tenant_user)
      revenue_account = account_by_slot!(tenant, "revenue")

      {task, _upload} =
        document_task!(tenant, %{
          "document_type" => "invoice",
          "invoice_number" => "HANDLER-EVIDENCE-1",
          "total_amount" => "10.00"
        })

      {:ok, task} =
        Inbox.update_task(
          task,
          %{metadata: Map.put(task.metadata, "total_amount", "99.00")},
          tenant: tenant.id,
          authorize?: false
        )

      socket =
        socket(%{
          tenant: tenant,
          current_user: user,
          actor: actor,
          detail: task,
          selected_customer: nil,
          inbox_request_id: "handler-evidence-#{Ecto.UUID.generate()}",
          inbox_session_digest: String.duplicate("a", 64)
        })

      params = %{
        "action" => "create_invoice",
        "task_id" => task.id,
        "lines" => %{
          "0" => %{
            "description" => "Service",
            "quantity" => "1",
            "rate" => "10.00",
            "amount" => "10.00",
            "account_id" => revenue_account.id
          }
        }
      }

      assert {:noreply, updated} = DocumentReviewHandlers.handle_approve(params, socket)
      message = Phoenix.Flash.get(updated.assigns.flash, :error)

      assert message =~ "could not be verified"
      refute message =~ ":document_approval"
    end

    test "create_expense submits exact header, line, and vendor UUID authority" do
      tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      {user, _tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
      actor = Actor.new(user, tenant, tenant_user)
      expense_account = account_by_slot!(tenant, "expense")
      cash_account = account_by_slot!(tenant, "cash")

      {:ok, vendor} =
        Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant.id,
            source_system: "document_review_test",
            source_id: "review-vendor-#{Ecto.UUID.generate()}",
            name: "Handler Review Vendor"
          },
          tenant: tenant.id,
          actor: actor
        )

      {task, _upload} =
        document_task!(tenant, %{
          "document_type" => "receipt",
          "merchant_name" => vendor.name,
          "receipt_date" => "2026-07-30",
          "receipt_total" => "18.75",
          "payment_method" => "cash",
          "currency" => "USD"
        })

      request_id = "handler-expense-#{Ecto.UUID.generate()}"
      session_digest = String.duplicate("b", 64)

      socket =
        socket(%{
          tenant: tenant,
          current_user: user,
          actor: actor,
          detail: task,
          inbox_request_id: request_id,
          inbox_session_digest: session_digest
        })

      assert {:noreply, _updated} =
               DocumentReviewHandlers.handle_approve(
                 %{
                   "action" => "create_expense",
                   "task_id" => task.id,
                   "vendor_id" => vendor.id,
                   "merchant_name" => vendor.name,
                   "receipt_date" => "2026-07-30",
                   "receipt_total" => "18.75",
                   "payment_method" => "cash"
                 },
                 socket
               )

      assert_receive :reload_and_advance

      expense =
        TenantRecords.one!(
          tenant.id,
          from(row in Expense,
            where: row.source_id == ^"document-review:#{task.id}:expense"
          )
        )

      mutation =
        TenantRecords.one!(
          tenant.id,
          from(row in CanonicalMutation,
            where: row.document_id == ^expense.id
          )
        )

      evidence = mutation.command["source_evidence"]
      input = mutation.command["input_payload"]
      reads = evidence["state"]["authoritative_reads"]

      assert mutation.read_set["source_evidence"] == evidence
      assert evidence["state"]["reviewed_payload_digest"] == CanonicalJSON.sha256(input)
      assert input["expense_account_id"] == expense_account.id
      assert input["payment_account_id"] == cash_account.id

      assert Enum.map(input["lines"], &{&1["line_key"], &1["expense_account_id"]}) == [
               {"document-review-line-1", expense_account.id}
             ]

      assert reads["header_accounts"] == %{
               "expense_account_id" => expense_account.id,
               "payment_account_id" => cash_account.id
             }

      assert reads["lines"] == [
               %{
                 "ordinal" => 0,
                 "line_key" => "document-review-line-1",
                 "account_id" => expense_account.id
               }
             ]

      assert reads["account_ids"] == Enum.sort([expense_account.id, cash_account.id])
      assert get_in(reads, ["vendor", "record", "id"]) == vendor.id

      assert evidence["state"]["actor"] == %{
               "tenant_id" => tenant.id,
               "user_id" => user.id,
               "tenant_user_id" => tenant_user.id,
               "membership_role" => Atom.to_string(actor.role),
               "membership_status" => Atom.to_string(tenant_user.invite_status),
               "request_id" => request_id,
               "session_digest" => session_digest
             }

      resolved = Inbox.get_task!(task.id, tenant: tenant.id, actor: actor)
      assert resolved.status == :resolved
      assert resolved.resolved_by_id == user.id

      assert get_in(resolved.metadata, [
               "document_approval_completion",
               "state",
               "document_id"
             ]) == expense.id
    end
  end

  describe "bank statement import" do
    test "creates canonical journal entries with account IDs, including no-code bank accounts" do
      tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      {user, _tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
      actor = Actor.new(user, tenant, tenant_user)

      {:ok, bank_gl_account} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "csv_upload",
            source_id: "operating-bank-no-code",
            name: "Operating Bank Without Code",
            type: "asset",
            active: true
          },
          tenant: tenant.id
        )

      assert is_nil(bank_gl_account.code)

      {:ok, bank_account} =
        Banking.create_bank_account(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "statement-bank",
            institution_name: "Test Bank",
            name: "Operating Checking",
            account_type: "checking",
            currency: "USD",
            gl_account_id: bank_gl_account.id
          },
          tenant: tenant.id
        )

      expense_account = account_by_slot!(tenant, "expense")
      revenue_account = account_by_slot!(tenant, "revenue")

      {:ok, task} =
        Inbox.create_task(
          %{
            tenant_id: tenant.id,
            task_type: :document_review,
            status: :open,
            priority: :normal,
            source_type: "upload",
            source_id: Ecto.UUID.generate(),
            title: "Review bank statement",
            metadata: %{
              "document_type" => "bank_statement",
              "transactions" => [
                %{
                  "date" => "2025-02-03",
                  "amount" => "-32.50",
                  "type" => "debit",
                  "description" => "EXAMPLE HOSTING"
                },
                %{
                  "date" => "2025-02-04",
                  "amount" => "300.00",
                  "type" => "credit",
                  "description" => "Stripe payout"
                }
              ]
            }
          },
          tenant: tenant.id
        )

      socket =
        socket(%{
          tenant: tenant,
          current_user: user,
          actor: actor,
          detail: task,
          selected_transaction_ids: MapSet.new([0, 1]),
          selected_bank_account_id: bank_account.id
        })

      assert {:noreply, updated} =
               DocumentReviewHandlers.handle_approve(
                 %{"action" => "import_transactions"},
                 socket
               )

      assert updated.assigns.flash == %{"success" => "Imported 2 transactions"}
      assert_receive :reload_and_advance

      {:ok, entries} = Ledger.list_journal_entries(tenant: tenant.id, load: [:lines])

      imported =
        Enum.filter(entries, &(&1.source_system == "bank_statement_import"))

      assert length(imported) == 2

      debit_entry = Enum.find(imported, &(&1.memo == "EXAMPLE HOSTING"))
      debit_lines = Enum.sort_by(debit_entry.lines, & &1.line_number)

      assert Enum.at(debit_lines, 0).account_id == expense_account.id
      assert Decimal.equal?(Enum.at(debit_lines, 0).debit_amount, Decimal.new("32.50"))
      assert Enum.at(debit_lines, 1).account_id == bank_gl_account.id
      assert is_nil(Enum.at(debit_lines, 1).account_code)
      assert Decimal.equal?(Enum.at(debit_lines, 1).credit_amount, Decimal.new("32.50"))

      credit_entry = Enum.find(imported, &(&1.memo == "Stripe payout"))
      credit_lines = Enum.sort_by(credit_entry.lines, & &1.line_number)

      assert Enum.at(credit_lines, 0).account_id == bank_gl_account.id
      assert is_nil(Enum.at(credit_lines, 0).account_code)
      assert Decimal.equal?(Enum.at(credit_lines, 0).debit_amount, Decimal.new("300.00"))
      assert Enum.at(credit_lines, 1).account_id == revenue_account.id
      assert Decimal.equal?(Enum.at(credit_lines, 1).credit_amount, Decimal.new("300.00"))

      {:ok, resolved_task} = Inbox.get_task(task.id, tenant: tenant.id)
      assert resolved_task.status == :resolved
    end
  end

  defp socket(assigns) do
    %Phoenix.LiveView.Socket{
      assigns:
        Map.merge(
          %{
            __changed__: %{},
            flash: %{},
            tenant: nil,
            current_user: nil,
            actor: nil,
            detail: nil,
            line_items: [],
            items: [],
            document_form: %{},
            line_visible_columns: ~w(item_id description quantity rate amount),
            line_column_picker_open: false
          },
          assigns
        )
    }
  end

  defp account_by_slot!(tenant, slot) do
    Account
    |> Ash.Query.for_read(:by_slot, %{slot: slot})
    |> Ash.read_one!(tenant: tenant.id)
  end

  defp document_task!(tenant, extracted) do
    bytes = "document-review-handler-#{System.unique_integer([:positive])}"
    path = Path.join(System.tmp_dir!(), "document-review-handler-#{Ecto.UUID.generate()}.pdf")
    File.write!(path, bytes)
    on_exit(fn -> File.rm(path) end)

    upload =
      Import.create_upload!(
        %{tenant_id: tenant.id, filename: "review.pdf", content_type: "application/pdf"},
        tenant: tenant.id
      )

    upload =
      Import.mark_upload_uploaded!(
        upload,
        %{
          storage_path: path,
          byte_size: byte_size(bytes),
          sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
        },
        tenant: tenant.id
      )

    extraction =
      DocumentExtractionEvidence.extraction(
        extracted,
        "handler-document-model",
        String.duplicate("d", 64)
      )

    {:ok, task} =
      TaskGenerator.create_from_document_extraction(upload, extracted,
        tenant_id: tenant.id,
        extraction_evidence: extraction
      )

    {:ok, metadata} = DocumentExtractionEvidence.finalize(task, upload)

    {:ok, task} =
      Inbox.update_task(task, %{metadata: metadata}, tenant: tenant.id, authorize?: false)

    upload_metadata = DocumentExtractionEvidence.upload_metadata(upload, task.metadata)

    upload =
      Import.mark_document_extraction_committed!(upload, %{meta: upload_metadata},
        tenant: tenant.id,
        authorize?: false
      )

    {task, upload}
  end

  defp source(filename) do
    __DIR__
    |> Path.join("../../../../lib/backfill_web/live/inbox/#{filename}")
    |> Path.expand()
    |> File.read!()
  end
end
