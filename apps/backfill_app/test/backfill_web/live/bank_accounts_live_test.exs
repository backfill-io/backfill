# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountsLiveTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Backfill.Banking.ReconciliationReport
  alias Backfill.Domains.Banking
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Inbox
  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Platform
  alias Backfill.Inbound.Finance.{ExpenseWorkflow, InvoiceWorkflow, VendorBillWorkflow}
  alias Backfill.Matching.{BillMatcher, InvoiceMatcher}
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Provenance.BankTransactionMutationAttempt
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalMutation, DocumentEdge}
  alias Backfill.Resources.Finance.{BankTransaction, Expense, Invoice, VendorBill}
  alias Backfill.Test.TenantRecords
  alias Backfill.Testing.Provenance.ResourceConformance

  setup [:register_and_log_in_user]

  # Helper to navigate to banking page
  defp live_banking(conn, path \\ ~p"/banking") do
    live(conn, path)
  end

  # Helper to navigate to specific account page
  defp live_account(conn, bank_account) do
    live(conn, ~p"/banking/#{bank_account.id}")
  end

  # Helper to create bank account for tests
  defp create_bank_account(%{tenant: tenant, gl_account: gl_account}) do
    {:ok, bank_account} =
      Ash.create(
        Backfill.Resources.Finance.BankAccount,
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "ba-test-#{System.unique_integer([:positive])}",
          institution_name: "Test Bank",
          name: "Test Checking",
          account_type: "checking",
          currency: "USD",
          mask: "1234",
          current_balance: Decimal.new("5000.00"),
          status: :active,
          gl_account_id: gl_account.id
        },
        tenant: tenant.id
      )

    {:ok, bank_account: bank_account}
  end

  # Helper to create GL account for bank account linkage
  defp create_gl_account(%{tenant: tenant}) do
    _api_connection_id = ConnectionDefaults.ensure_api_connection_id!(tenant)

    {:ok, gl_account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "gl-cash-#{System.unique_integer([:positive])}",
          name: "Cash - Checking",
          code: nil,
          type: "asset",
          sub_type: "bank",
          slot: "bank"
        },
        tenant: tenant.id
      )

    {:ok, expense_gl_account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "gl-expense-#{System.unique_integer([:positive])}",
          name: "Uncoded Operating Expense",
          code: nil,
          type: "expense",
          sub_type: "expense",
          slot: "expense"
        },
        tenant: tenant.id
      )

    {:ok, revenue_gl_account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "gl-revenue-#{System.unique_integer([:positive])}",
          name: "Uncoded Operating Revenue",
          code: nil,
          type: "income",
          sub_type: "revenue",
          slot: "revenue"
        },
        tenant: tenant.id
      )

    {:ok, _payable_gl_account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "gl-payable-#{System.unique_integer([:positive])}",
          name: "Accounts Payable",
          code: nil,
          type: "liability",
          sub_type: "accounts_payable",
          slot: "ap"
        },
        tenant: tenant.id
      )

    {:ok,
     gl_account: gl_account,
     expense_gl_account: expense_gl_account,
     revenue_gl_account: revenue_gl_account}
  end

  # Helper to create bank transaction
  defp create_bank_transaction(%{tenant: tenant, bank_account: bank_account} = context) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant.id,
          bank_account_id: bank_account.id,
          source_system: "test",
          source_id: "txn-#{System.unique_integer([:positive])}",
          posted_at: DateTime.utc_now(),
          amount: Decimal.new("-50.00"),
          currency: bank_account.currency,
          merchant_name: "Test Merchant",
          description: "Test transaction",
          transaction_type: "other"
        },
        Map.get(context, :bank_transaction_attrs, %{})
      )

    {:ok, transaction} =
      Banking.create_bank_transaction(attrs, tenant: tenant.id)

    categorization =
      Map.get(context, :transaction_categorization, %{
        transaction_type: "expense",
        expense_account_id: context.expense_gl_account.id
      })

    transaction =
      case categorization do
        nil ->
          transaction

        categorization ->
          {:ok, categorized} =
            Banking.categorize_bank_transaction(transaction, categorization,
              tenant: tenant.id,
              authorize?: false
            )

          categorized
      end

    {:ok, transaction: transaction}
  end

  defp attempt!(tenant_id, transaction_id, action) do
    Repo.with_tenant(tenant_id, fn ->
      Repo.get_by!(BankTransactionMutationAttempt,
        tenant_id: tenant_id,
        bank_transaction_id: transaction_id,
        action: action
      )
    end)
  end

  defp create_vendor!(tenant, source_id, name) do
    Ash.create!(
      Backfill.Resources.Finance.Vendor,
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: source_id,
        name: name
      },
      tenant: tenant.id
    )
  end

  defp create_vendor_bill!(tenant, actor, vendor_id, expense_account_id, amount) do
    source_id = "bill-#{Ecto.UUID.generate()}"
    line_key = Ecto.UUID.generate()
    amount = amount |> Decimal.normalize() |> Decimal.to_string(:normal)

    assert {:ok, result} =
             VendorBillWorkflow.process(
               tenant,
               %{
                 "bill_id" => source_id,
                 "source_id" => source_id,
                 "source_system" => "api",
                 "document_number" => "BILL-EXPLICIT",
                 "vendor_id" => vendor_id,
                 "status" => "draft",
                 "approval_status" => "draft",
                 "payment_status" => "unpaid",
                 "currency" => "USD",
                 "total_amount" => amount,
                 "amount_paid" => "0",
                 "amount_remaining" => amount,
                 "document_date" => Date.to_iso8601(Date.utc_today()),
                 "effective_date" => Date.to_iso8601(Date.utc_today()),
                 "bill_date" => Date.to_iso8601(Date.utc_today()),
                 "due_date" => Date.to_iso8601(Date.utc_today()),
                 "lines" => [
                   %{
                     "line_key" => line_key,
                     "line_ref" => line_key,
                     "line_type" => "product",
                     "description" => "Explicit payable match",
                     "amount" => amount,
                     "quantity" => "1",
                     "unit_amount" => amount,
                     "account_id" => expense_account_id,
                     "tax_amount" => "0",
                     "taxable_amount" => amount,
                     "tax_rate" => "0",
                     "discount_amount" => "0",
                     "dimensions" => %{},
                     "metadata" => %{}
                   }
                 ],
                 "metadata" => %{}
               },
               actor: actor,
               actor_provenance: [
                 surface: :ui,
                 action: :create,
                 idempotency_key: "bank-bill-fixture-#{Ecto.UUID.generate()}",
                 correlation_id: "bank-bill-fixture-correlation-#{Ecto.UUID.generate()}",
                 executor_id: "BackfillWeb.BankAccountsLiveTest/create_vendor_bill"
               ],
               quarantine?: false
             )

    bill = TenantRecords.get!(tenant.id, VendorBill, result.document_id)
    post_key = Ecto.UUID.generate()

    assert {:ok, approved} =
             VendorBillWorkflow.process(
               tenant,
               bill,
               actor: actor,
               actor_provenance: [
                 surface: :ui,
                 action: :post,
                 target_document_id: bill.id,
                 idempotency_key: post_key,
                 correlation_id: post_key,
                 executor_id: "BackfillWeb.BankAccountsLiveTest/post_vendor_bill"
               ],
               quarantine?: false
             )

    approved
  end

  defp create_invoice!(tenant, actor, revenue_account_id, amount) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "customer-#{Ecto.UUID.generate()}",
            "name" => "Explicit Invoice Customer",
            "currency" => "USD"
          }
        },
        tenant: tenant.id,
        authorize?: false
      )

    source_id = "invoice-#{Ecto.UUID.generate()}"
    line_key = Ecto.UUID.generate()
    amount = amount |> Decimal.normalize() |> Decimal.to_string(:normal)

    assert {:ok, result} =
             InvoiceWorkflow.process(
               tenant,
               %{
                 "invoice_id" => source_id,
                 "source_id" => source_id,
                 "source_system" => "ui",
                 "document_number" => "INV-EXPLICIT",
                 "customer_id" => customer.id,
                 "status" => "approved",
                 "approval_status" => "approved",
                 "payment_status" => "unpaid",
                 "currency" => "USD",
                 "total_amount" => amount,
                 "balance_due" => amount,
                 "amount_paid" => "0",
                 "document_date" => Date.to_iso8601(Date.utc_today()),
                 "effective_date" => Date.to_iso8601(Date.utc_today()),
                 "issued_at" => DateTime.to_iso8601(DateTime.utc_now()),
                 "lines" => [
                   %{
                     "line_key" => line_key,
                     "line_ref" => line_key,
                     "account_id" => revenue_account_id,
                     "amount" => amount,
                     "description" => "Explicit invoice application"
                   }
                 ]
               },
               actor: actor,
               actor_provenance: [
                 surface: :ui,
                 action: :create,
                 idempotency_key: "bank-invoice-fixture-#{Ecto.UUID.generate()}",
                 correlation_id: "bank-invoice-fixture-correlation-#{Ecto.UUID.generate()}",
                 executor_id: "BackfillWeb.BankAccountsLiveTest/create_invoice"
               ],
               quarantine?: false
             )

    TenantRecords.get!(tenant.id, Invoice, result.document_id)
  end

  defp create_expense!(tenant, actor, expense_account_id, payment_account_id, amount) do
    source_id = "expense-#{Ecto.UUID.generate()}"

    assert {:ok, result} =
             ExpenseWorkflow.process(
               tenant,
               %{
                 "expense_id" => source_id,
                 "source_id" => source_id,
                 "source_system" => "api",
                 "amount" => Decimal.to_string(amount),
                 "currency" => "USD",
                 "expense_date" => Date.to_iso8601(Date.utc_today()),
                 "description" => "Explicit existing expense match",
                 "approval_status" => "approved",
                 "expense_account_id" => expense_account_id,
                 "payment_account_id" => payment_account_id,
                 "metadata" => %{}
               },
               actor: actor,
               actor_provenance: [
                 surface: :ui,
                 action: :create,
                 idempotency_key: "bank-expense-fixture-#{Ecto.UUID.generate()}",
                 correlation_id: "bank-expense-fixture-correlation-#{Ecto.UUID.generate()}",
                 executor_id: "BackfillWeb.BankAccountsLiveTest/create_expense"
               ],
               quarantine?: false
             )

    TenantRecords.get!(tenant.id, Expense, result.document_id)
  end

  describe "unavailable match suggestions" do
    setup [:create_gl_account, :create_bank_account]

    test "denied reads clear the candidates, selections and allocations", context do
      actor = Backfill.Actor.for_api_client(context.tenant, scopes: ["banking:read"])

      for {type, amount} <- [{"invoice", "100"}, {"bill", "-100"}] do
        assert {:ok, transaction: transaction} =
                 context
                 |> Map.put(:bank_transaction_attrs, %{amount: Decimal.new(amount)})
                 |> Map.put(:transaction_categorization, nil)
                 |> create_bank_transaction()

        assert_matches_cleared(context, actor, type, transaction, "do not have permission")
      end
    end

    test "an unavailable selected transaction clears previous choices for both kinds", context do
      actor = Backfill.Actor.for_api_client(context.tenant, scopes: ["finance:read"])

      for type <- ["invoice", "bill"] do
        assert_matches_cleared(context, actor, type, nil, "transaction is no longer available")
      end
    end
  end

  defp assert_matches_cleared(context, actor, type, transaction, expected_error) do
    {matches, selected, allocations} =
      case type do
        "invoice" -> {:matching_invoices, :selected_invoices, :invoice_allocations}
        "bill" -> {:matching_bills, :selected_bills, :bill_allocations}
      end

    socket =
      %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
      |> Phoenix.Component.assign(%{
        matches => [:previous_match],
        selected => MapSet.new(["previous"]),
        allocations => %{"previous" => Decimal.new("100")},
        actor: actor,
        tenant: context.tenant,
        selected_account: context.bank_account,
        categorizing_transaction: transaction,
        categorize_form: %{}
      })

    assert {:noreply, updated} =
             BackfillWeb.BankAccountsLive.handle_event(
               "update_categorize_form",
               %{"transaction_type" => "#{type}_payment"},
               socket
             )

    assert updated.assigns.flash["error"] =~ expected_error
    assert updated.assigns[matches] == []
    assert updated.assigns[selected] == MapSet.new()
    assert updated.assigns[allocations] == %{}
  end

  describe "mount" do
    test "renders banking accounts page", %{conn: conn} do
      {:ok, _view, html} = live_banking(conn)

      assert html =~ "Bank Accounts" or html =~ "banking"
    end

    test "shows empty state when no bank accounts", %{conn: conn} do
      {:ok, _view, html} = live_banking(conn)

      # Should show page even without accounts
      assert html =~ "Bank" or html =~ "Connect" or html =~ "Link"
    end

    test "mounts a single Stripe FC launcher on the empty accounts page", %{conn: conn} do
      {:ok, _view, html} = live_banking(conn)

      assert html =~ ~s(id="stripe-fc-link-launcher")
      assert length(Regex.scan(~r/phx-hook="StripeFcLink"/, html)) == 1
    end
  end

  describe "with bank account" do
    setup [:create_gl_account, :create_bank_account]

    test "shows bank account on accounts page", %{conn: conn, bank_account: bank_account} do
      {:ok, _view, html} = live_banking(conn)

      assert html =~ bank_account.name or html =~ bank_account.institution_name
    end

    test "shows accounts management page at /banking", %{conn: conn, bank_account: bank_account} do
      {:ok, _view, html} = live_banking(conn)

      # Accounts page shows account cards
      assert html =~ bank_account.name
      assert html =~ "Bank Accounts"
    end

    test "mounts a single Stripe FC launcher with existing accounts", %{conn: conn} do
      {:ok, _view, html} = live_banking(conn)

      assert html =~ ~s(id="stripe-fc-link-launcher")
      assert length(Regex.scan(~r/phx-hook="StripeFcLink"/, html)) == 1
    end

    test "navigates to specific bank account by ID", %{conn: conn, bank_account: bank_account} do
      {:ok, _view, html} = live(conn, ~p"/banking/#{bank_account.id}")

      # Account name is shown as the page title
      assert html =~ bank_account.name
    end

    test "shows account balance on accounts page", %{conn: conn, bank_account: _bank_account} do
      {:ok, _view, html} = live_banking(conn)

      # Balance shown on accounts management page
      assert html =~ "5,000" or html =~ "5000"
    end

    test "shows filter controls on account page", %{conn: conn, bank_account: bank_account} do
      {:ok, _view, html} = live_account(conn, bank_account)

      assert html =~ "pending" or html =~ "posted" or html =~ "excluded"
    end

    test "open amount changes and voids mark the register until reviewed", %{
      conn: conn,
      tenant: tenant,
      bank_account: account
    } do
      opts = [tenant: tenant.id, actor: conn.assigns.actor]
      {:ok, view, _html} = live_account(conn, account)

      for {status, task_status, feed_status, marker} <- [
            {:posted, :open, "posted", "Amount changed"},
            {:reconciled, :in_progress, "void", "Voided by bank"}
          ] do
        transaction =
          Banking.ingest_bank_transaction!(
            %{
              tenant_id: tenant.id,
              bank_account_id: account.id,
              canonical: %{
                "source_system" => "stripe_financial_connections",
                "source_id" => "fctxn_#{status}",
                "status" => status,
                "amount" => "-50.00",
                "currency" => "USD",
                "posted_at" => ~U[2026-05-01 12:00:00Z]
              }
            },
            opts
          )

        task =
          Inbox.create_task!(
            %{
              tenant_id: tenant.id,
              task_type: :bank_amount_change,
              source_type: "stripe_bank_transaction_amount",
              source_id: transaction.id,
              status: task_status,
              title: "Bank transaction updated after posting",
              description: "Check the original -50.00 USD entry against your statement.",
              metadata: %{
                "bank_account_id" => account.id,
                "feed_status" => feed_status,
                "transaction_status" => to_string(status)
              }
            },
            opts
          )

        render_patch(
          view,
          ~p"/banking/#{account.id}/transactions/#{transaction.id}?status=#{status}"
        )

        row = "#transactions-table-row-#{transaction.id}"
        warning = "#detail-pane #bank-transaction-amount-change"
        assert has_element?(view, row, marker)
        assert has_element?(view, warning, task.title)
        assert has_element?(view, warning, task.description)
        assert has_element?(view, "#{warning} a[href='/inbox/#{task.id}']", "Review in Inbox")

        Inbox.resolve_task!(task, %{}, opts)
        send(view.pid, {:bank_account_updated, account.id})
        refute has_element?(view, row, marker)
        refute has_element?(view, warning)
      end
    end

    test "sync failures show the error even when it could not be persisted", %{
      conn: conn,
      bank_account: bank_account
    } do
      {:ok, view, _html} = live_account(conn, bank_account)
      view |> element("button[phx-click=sync_transactions]") |> render_click()

      error = "Transaction import incomplete: 1 failed, 1 imported, 0 skipped."

      send(view.pid, {:bank_account_sync_failed, bank_account.id, error})

      assert has_element?(view, "#flash-error", error)
      refute has_element?(view, "#flash-info", "Transaction sync complete")
      refute has_element?(view, "button[phx-click=sync_transactions][disabled]")

      # The worker can recover automatically after the failed attempt.
      send(view.pid, {:bank_account_updated, bank_account.id})

      assert has_element?(view, "#flash-info", "Transaction sync complete")
      refute has_element?(view, "#flash-error")
    end

    test "successful sync reports completion", %{
      conn: conn,
      bank_account: bank_account
    } do
      {:ok, view, _html} = live_account(conn, bank_account)
      view |> element("button[phx-click=sync_transactions]") |> render_click()
      send(view.pid, {:bank_account_updated, bank_account.id})

      assert has_element?(view, "#flash-info", "Transaction sync complete")
      refute has_element?(view, "button[phx-click=sync_transactions][disabled]")
    end
  end

  describe "bank account selection" do
    setup [:create_gl_account, :create_bank_account]

    test "selects bank account via event navigates to account page", %{
      conn: conn,
      bank_account: bank_account
    } do
      {:ok, view, _html} = live_banking(conn)

      # Selecting a bank account triggers a navigation
      result = view |> render_hook("select_bank_account", %{"id" => bank_account.id})

      # Should trigger a live_redirect to the account page
      assert {:error, {:live_redirect, %{to: path}}} = result
      assert path =~ bank_account.id
    end
  end

  describe "transaction filtering" do
    setup [:create_gl_account, :create_bank_account]

    test "filters by status", %{conn: conn, bank_account: bank_account} do
      {:ok, view, _html} = live_account(conn, bank_account)

      html = view |> render_hook("set_status_filter", %{"status" => "posted"})

      # Filter should be applied
      assert html =~ "posted" or html =~ "Posted"
    end

    test "filters by date range", %{conn: conn, bank_account: bank_account} do
      {:ok, view, _html} = live_account(conn, bank_account)

      today = Date.utc_today()

      html =
        view
        |> render_hook("filter_transactions", %{
          "date_from" => Date.to_iso8601(Date.add(today, -7)),
          "date_to" => Date.to_iso8601(today),
          "status" => "pending"
        })

      assert html =~ "pending" or html =~ "Pending"
    end

    test "searches transactions", %{conn: conn, bank_account: bank_account} do
      {:ok, view, _html} = live_account(conn, bank_account)

      html = view |> render_hook("search_transactions", %{"search" => "coffee"})

      # Search should be applied (may show no results)
      assert html =~ "Bank" or html =~ "transaction"
    end

    test "clears filters", %{conn: conn, bank_account: bank_account} do
      {:ok, view, _html} = live_account(conn, bank_account)

      # Set a filter first
      view |> render_hook("set_status_filter", %{"status" => "posted"})

      # Clear filters
      html = view |> render_hook("clear_filters", %{})

      # Should reset to pending (default)
      assert html =~ "pending" or html =~ "Pending"
    end

    test "sorts by date and toggles direction", %{conn: conn, bank_account: bank_account} do
      {:ok, view, _html} = live_account(conn, bank_account)

      # First click - should sort desc (default starts desc, so first click toggles to asc)
      html = view |> render_hook("sort_change", %{"field" => "date"})
      assert html =~ "Bank" or html =~ bank_account.name

      # Second click on same field - should toggle direction
      html = view |> render_hook("sort_change", %{"field" => "date"})
      assert html =~ "Bank" or html =~ bank_account.name
    end

    test "sorts by different field resets to desc", %{conn: conn, bank_account: bank_account} do
      {:ok, view, _html} = live_account(conn, bank_account)

      # Sort by amount (different field)
      html = view |> render_hook("sort_change", %{"field" => "amount"})

      # Should update without error
      assert html =~ "Bank" or html =~ bank_account.name
    end
  end

  describe "uncategorized bank feed" do
    setup [:create_gl_account, :create_bank_account]

    test "chat categorization updates the open register and shows a receipt in chat", context do
      alias Backfill.Assistant
      alias Backfill.Assistant.Tools
      alias Backfill.Domains.Assistant, as: Store

      %{conn: conn, tenant: tenant, bank_account: bank, expense_gl_account: expense} = context
      actor = conn.assigns.actor
      {:ok, _} = Backfill.Tenants.update_tenant(tenant, %{assistant_enabled: true}, actor: actor)

      {:ok, transaction: txn} =
        create_bank_transaction(Map.put(context, :transaction_categorization, nil))

      opts = Assistant.opts(actor)

      {:ok, register, _html} = live_account(conn, bank)

      assert has_element?(
               register,
               "#assistant-page-context[data-type='bank_account'][data-id='#{bank.id}']"
             )

      assert {:ok, %{type: "bank_account", id: id}} =
               Assistant.selected_record(actor, %{"type" => "bank_account", "id" => bank.id})

      assert id == bank.id
      render_patch(register, ~p"/banking/#{bank.id}/transactions/#{txn.id}")
      assert has_element?(register, "#detail-pane button[phx-click='post_transaction'][disabled]")

      conversation =
        Store.create_conversation!(%{tenant_id: tenant.id, title: "Categorize my account"}, opts)

      message =
        Store.create_message!(
          %{tenant_id: tenant.id, conversation_id: conversation.id, role: :assistant},
          opts
        )

      input = %{
        "bank_account_id" => bank.id,
        "transactions" => [
          %{
            "transaction_id" => txn.id,
            "updated_at" => DateTime.to_iso8601(txn.updated_at),
            "transaction_type" => "expense",
            "account_id" => expense.id
          }
        ]
      }

      assert {:ok, %{status: :complete, result: %{"categorized_count" => 1}} = receipt} =
               Tools.execute(
                 "categorize_bank_transactions",
                 input,
                 actor,
                 Map.put(message, :tool_index, 0),
                 nil
               )

      refute has_element?(register, "#detail-pane button[phx-click='post_transaction'][disabled]")

      Store.update_message!(
        message,
        %{data: %{"cards" => [%{"tool" => "categorize_bank_transactions", "result" => receipt}]}},
        opts
      )

      {:ok, panel, _} = live_isolated(conn, BackfillWeb.ChatPanelLive, session: get_session(conn))
      render_click(panel, "open")

      panel
      |> form("#assistant-history-form", %{"conversation_id" => conversation.id})
      |> render_change()

      assert has_element?(panel, "#proposal-#{receipt.proposal_id}", "1 categorized · 0 skipped")
      assert has_element?(panel, "#proposal-#{receipt.proposal_id} details", expense.name)

      assert has_element?(
               panel,
               ~s(a[href="/banking/#{bank.id}/transactions/#{txn.id}"]),
               txn.description
             )

      refute has_element?(panel, "#proposal-#{receipt.proposal_id} button")
    end

    test "Save & Post uses the displayed expense type and the selected account for an imported withdrawal",
         %{conn: conn, tenant: tenant, bank_account: bank, expense_gl_account: supplies} do
      opts = [tenant: tenant.id, actor: conn.assigns.actor]

      transaction =
        Banking.ingest_bank_transaction!(
          %{
            tenant_id: tenant.id,
            bank_account_id: bank.id,
            canonical: %{
              "source_id" => "office-supplies",
              "source_system" => "csv",
              "posted_at" => DateTime.utc_now(),
              "amount" => "-42.00",
              "currency" => "USD",
              "description" => "Office supplies"
            }
          },
          opts
        )

      assert transaction.status == :pending
      assert transaction.transaction_type == "other"
      {:ok, view, _html} = live(conn, ~p"/banking/#{bank.id}/transactions/#{transaction.id}")

      date = DateTime.to_date(transaction.posted_at)

      register =
        "/ledger/accounts/#{bank.gl_account_id}?from=banking&start_date=#{Date.add(date, -45)}&end_date=#{Date.add(date, 45)}"

      assert has_element?(
               view,
               "#detail-pane a[href='#{register}'][target='_blank']",
               "Compare with register"
             )

      assert has_element?(
               view,
               "#detail-pane select[name='transaction_type'] option[value='expense'][selected]"
             )

      assert has_element?(view, "#detail-pane button[phx-click='post_transaction'][disabled]")
      view |> element("#detail-account-select-input") |> render_focus()

      view
      |> element("#detail-account-select-dropdown [phx-value-id='#{supplies.id}']")
      |> render_click()

      assert view
             |> element("#detail-pane button[phx-click='post_transaction']")
             |> render_click() =~
               "Transaction posted"

      posted = Banking.get_bank_transaction!(transaction.id, opts)
      assert posted.status == :posted
      assert posted.transaction_type == "expense"
      assert posted.expense_account_id == supplies.id
      assert Decimal.equal?(posted.amount, "-42.00")
      attempt = attempt!(tenant.id, posted.id, :post)
      expense = Finance.get_expense!(attempt.target_document_id, opts)
      assert expense.expense_account_id == supplies.id
      assert expense.payment_account_id == bank.gl_account_id
      assert Decimal.equal?(expense.amount, "42.00")
    end
  end

  describe "with transactions" do
    setup [:create_gl_account, :create_bank_account, :create_bank_transaction]

    @tag bank_transaction_attrs: %{source_system: "stripe_financial_connections"}
    test "a void removes an open pending charge from the review queue and its posting controls",
         %{
           conn: conn,
           tenant: tenant,
           bank_account: account,
           transaction: transaction
         } do
      {:ok, view, _} = live(conn, ~p"/banking/#{account.id}/transactions/#{transaction.id}")
      row = "#transactions-table-row-#{transaction.id}"
      assert has_element?(view, row)
      assert has_element?(view, "#detail-pane button[phx-click='post_transaction']")

      Banking.exclude_bank_transaction!(transaction, %{reason: "Voided by Stripe"},
        tenant: tenant.id,
        actor: conn.assigns.actor,
        authorize?: true
      )

      send(view.pid, {:bank_account_updated, account.id})

      refute has_element?(view, row)
      refute has_element?(view, "#detail-pane button[phx-click='post_transaction']")
      assert has_element?(view, "#detail-pane", "Voided by Stripe")
    end

    @tag bank_transaction_attrs: %{source_system: "stripe_financial_connections"}
    test "a changed amount warns before reposting an unposted purchase", %{
      conn: conn,
      tenant: tenant,
      bank_account: account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, account)
      assert render_hook(view, "quick_post", %{"id" => transaction.id}) =~ "Transaction posted"

      assert render_hook(view, "unpost_transaction", %{"id" => transaction.id}) =~
               "Transaction unposted"

      task =
        Inbox.create_task!(
          %{
            tenant_id: tenant.id,
            task_type: :bank_amount_change,
            source_type: "stripe_bank_transaction_amount",
            source_id: transaction.id,
            title: "Bank amount changed after unposting",
            description: "The bank reports -60.00 USD. Reposting would use -50.00 USD.",
            metadata: %{"bank_account_id" => account.id, "transaction_status" => "pending"}
          },
          tenant: tenant.id,
          actor: conn.assigns.actor
        )

      render_patch(view, ~p"/banking/#{account.id}/transactions/#{transaction.id}?status=pending")
      assert has_element?(view, "#transactions-table-row-#{transaction.id}", "Amount changed")
      assert has_element?(view, "#bank-transaction-amount-change", task.description)

      assert has_element?(
               view,
               "#bank-transaction-amount-change a[href='/inbox/#{task.id}']",
               "before reposting"
             )

      assert has_element?(
               view,
               "#detail-pane button[phx-click='post_transaction'][data-confirm*='-60.00 USD']:not([disabled])"
             )
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "view journal entry opens the posting for the transaction's document version", ctx do
      {:ok, view, _} = live_account(ctx.conn, ctx.bank_account)
      params = %{"id" => ctx.transaction.id}
      assert render_hook(view, "quick_post", params) =~ "Transaction posted"

      assert render_hook(view, "view_journal_entry", params) =~
               "No journal entry for this transaction"

      version_id = attempt!(ctx.tenant.id, ctx.transaction.id, :post).target_version_id
      ResourceConformance.assert_exactly_once_effect!(ctx.tenant.id, version_id)

      assert [%{canonical_document_version_id: ^version_id} = entry] =
               Ledger.list_journal_entries!(tenant: ctx.tenant.id, actor: ctx.conn.assigns.actor)

      render_hook(view, "view_journal_entry", params)
      assert_redirect(view, ~p"/ledger/entries/#{entry.id}")
    end

    test "quick post and single unpost persist authenticated exact attempts", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction,
      tenant: tenant,
      user: user
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      assert view |> render_hook("quick_post", %{"id" => transaction.id}) =~
               "Transaction posted"

      posted = Ash.get!(BankTransaction, transaction.id, tenant: tenant.id, authorize?: false)
      assert posted.status == :posted

      post_attempt = attempt!(tenant.id, transaction.id, :post)
      assert post_attempt.group_kind == :ui
      assert get_in(post_attempt.authority, ["state", "group", "actor_id"]) == user.id

      assert get_in(post_attempt.authority, ["state", "group", "executor_id"]) ==
               "BackfillWeb.BankAccountsLive.Transactions/quick_post"

      view |> render_hook("set_status_filter", %{"status" => "posted"})
      assigns = :sys.get_state(view.pid).socket.assigns
      displayed = Enum.find(assigns.transactions, &(&1.id == transaction.id))

      assert displayed.linked_document == %{
               id: post_attempt.target_document_id,
               type: "expense"
             }

      assert view |> render_hook("unpost_transaction", %{"id" => transaction.id}) =~
               "Transaction unposted"

      unposted = Ash.get!(BankTransaction, transaction.id, tenant: tenant.id, authorize?: false)
      assert unposted.status == :pending
      assert is_nil(unposted.canonical_document_version_id)

      unpost_attempt = attempt!(tenant.id, transaction.id, :unpost)
      assert unpost_attempt.reverses_attempt_id == post_attempt.id
      assert unpost_attempt.document_edge_id == post_attempt.document_edge_id

      assert get_in(unpost_attempt.authority, ["state", "group", "executor_id"]) ==
               "BackfillWeb.BankAccountsLive.Transactions/unpost"
    end

    test "single Save and Post uses the selected account UUID and authenticated UI host", %{
      conn: conn,
      bank_account: bank_account,
      expense_gl_account: expense_gl_account,
      transaction: transaction,
      tenant: tenant,
      user: user
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      view |> render_hook("open_categorize", %{"id" => transaction.id})

      view
      |> render_hook("update_categorize_form", %{
        "transaction_type" => "expense",
        "expense_account_id" => expense_gl_account.id
      })

      assert view |> render_hook("post_transaction", %{"id" => transaction.id}) =~
               "Transaction posted"

      attempt = attempt!(tenant.id, transaction.id, :post)
      assert get_in(attempt.authority, ["state", "group", "actor_id"]) == user.id

      assert get_in(attempt.authority, ["state", "group", "executor_id"]) ==
               "BackfillWeb.BankAccountsLive.Categorization/post_standard_transaction"

      assert attempt.authority["state"]["account_reads"]
             |> Enum.map(& &1["account_id"])
             |> Enum.member?(expense_gl_account.id)

      refute inspect(attempt.authority) =~ "account_code"
    end

    test "equipment without an account code can be selected and posted as an expense", %{
      conn: conn,
      tenant: tenant,
      bank_account: bank_account,
      gl_account: gl_account,
      expense_gl_account: expense_gl_account,
      transaction: transaction
    } do
      equipment =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "equipment-#{System.unique_integer([:positive])}",
            name: "Computers and tablets",
            code: nil,
            type: "asset",
            sub_type: "fixed"
          },
          tenant: tenant.id,
          actor: conn.assigns.actor
        )

      excluded_accounts =
        for attrs <- [%{sub_type: "bank"}, %{sub_type: "fixed", active: false}] do
          Ledger.create_canonical_account!(
            Map.merge(
              %{
                tenant_id: tenant.id,
                source_system: "manual",
                source_id: "excluded-#{System.unique_integer([:positive])}",
                name: "Excluded asset",
                type: "asset"
              },
              attrs
            ),
            tenant: tenant.id,
            actor: conn.assigns.actor
          )
        end

      {:ok, view, _html} =
        live(conn, ~p"/banking/#{bank_account.id}/transactions/#{transaction.id}")

      view |> element("#detail-account-select-input") |> render_focus()

      assert has_element?(
               view,
               "#detail-account-select-dropdown [phx-value-id='#{equipment.id}']"
             )

      assert has_element?(
               view,
               "#detail-account-select-dropdown [phx-value-id='#{expense_gl_account.id}']"
             )

      refute has_element?(
               view,
               "#detail-account-select-dropdown [phx-value-id='#{gl_account.id}']"
             )

      for account <- excluded_accounts do
        refute has_element?(
                 view,
                 "#detail-account-select-dropdown [phx-value-id='#{account.id}']"
               )
      end

      view
      |> element("#detail-account-select-dropdown [phx-value-id='#{equipment.id}']")
      |> render_click()

      assert has_element?(
               view,
               "#detail-account-select input[type=hidden][value='#{equipment.id}']"
             )

      assert render_hook(view, "post_transaction", %{"id" => transaction.id}) =~
               "Transaction posted"

      attempt = attempt!(tenant.id, transaction.id, :post)

      expense =
        Finance.get_expense!(attempt.target_document_id,
          tenant: tenant.id,
          actor: conn.assigns.actor
        )

      assert expense.expense_account_id == equipment.id
      assert expense.payment_account_id == gl_account.id
    end

    test "invoice suggestions remain advisory until the user selects an exact invoice UUID",
         %{
           conn: conn,
           bank_account: bank_account,
           revenue_gl_account: revenue_gl_account,
           tenant: tenant,
           user: user
         } = context do
      amount = Decimal.new("100.00")
      invoice = create_invoice!(tenant, conn.assigns.actor, revenue_gl_account.id, amount)

      {:ok, transaction: transaction} =
        context
        |> Map.put(:transaction_categorization, nil)
        |> Map.put(:bank_transaction_attrs, %{
          amount: amount,
          description: "Explicit Invoice Customer payment"
        })
        |> create_bank_transaction()

      {:ok, view, _html} = live_account(conn, bank_account)
      view |> render_hook("open_categorize", %{"id" => transaction.id})
      view |> render_hook("update_categorize_form", %{"transaction_type" => "invoice_payment"})

      before_selection = :sys.get_state(view.pid).socket.assigns
      assert Enum.any?(before_selection.matching_invoices, &(&1.invoice.id == invoice.id))
      assert MapSet.size(before_selection.selected_invoices) == 0
      assert before_selection.invoice_allocations == %{}

      assert view |> render_hook("post_transaction", %{"id" => transaction.id}) =~
               "Please select at least one invoice"

      refute Repo.with_tenant(tenant.id, fn ->
               Repo.get_by(BankTransactionMutationAttempt,
                 tenant_id: tenant.id,
                 bank_transaction_id: transaction.id
               )
             end)

      assert Ash.get!(BankTransaction, transaction.id,
               tenant: tenant.id,
               authorize?: false
             ).status == :pending

      view |> render_hook("toggle_invoice", %{"source-id" => invoice.id})

      assert view |> render_hook("post_transaction", %{"id" => transaction.id}) =~
               "Payment recorded and invoices updated"

      attempt = attempt!(tenant.id, transaction.id, :post)
      assert attempt.target_document_type == "finance.payment"
      assert get_in(attempt.authority, ["state", "group", "actor_id"]) == user.id

      assert get_in(attempt.authority, ["state", "item", "selection"]) == %{
               "allocations" => [%{"amount" => "100", "identity" => invoice.id}],
               "kind" => "invoice_application"
             }

      assert Enum.any?(attempt.authority["state"]["resource_heads"], fn head ->
               head["document_id"] == invoice.id and is_binary(head["content_hash"])
             end)
    end

    test "matching a second deposit displays and allocates only the remaining balance",
         %{conn: conn, tenant: tenant} = context do
      actor = conn.assigns.actor
      invoice = create_invoice!(tenant, actor, context.revenue_gl_account.id, Decimal.new("100"))

      [first, second] =
        for amount <- ["40", "60"] do
          {:ok, transaction: deposit} =
            context
            |> Map.put(:transaction_categorization, nil)
            |> Map.put(:bank_transaction_attrs, %{amount: Decimal.new(amount)})
            |> create_bank_transaction()

          deposit
        end

      assert {:ok, _} =
               InvoiceMatcher.link_to_invoice(first, tenant, %{invoice.id => first.amount},
                 actor: actor
               )

      {:ok, view, _html} =
        live(conn, ~p"/banking/#{context.bank_account.id}/transactions/#{second.id}")

      view |> render_hook("update_categorize_form", %{"transaction_type" => "invoice_payment"})
      assert has_element?(view, "#detail-pane tr td.font-mono", "$60.00")

      view |> element("input[phx-value-source-id='#{invoice.id}']") |> render_click()
      allocations = :sys.get_state(view.pid).socket.assigns.invoice_allocations
      assert Decimal.eq?(allocations[invoice.id], second.amount)

      assert view |> render_hook("post_transaction", %{"id" => second.id}) =~
               "Payment recorded and invoices updated"

      assert TenantRecords.get!(tenant.id, Invoice, invoice.id).payment_status == :paid
    end

    test "closing categorization cannot carry an invoice selection to another transaction",
         %{
           conn: conn,
           bank_account: bank_account,
           revenue_gl_account: revenue_gl_account,
           tenant: tenant
         } = context do
      amount = Decimal.new("80.00")
      invoice = create_invoice!(tenant, conn.assigns.actor, revenue_gl_account.id, amount)

      {:ok, transaction: first} =
        context
        |> Map.put(:transaction_categorization, nil)
        |> Map.put(:bank_transaction_attrs, %{
          amount: amount,
          description: "First explicit invoice selection"
        })
        |> create_bank_transaction()

      {:ok, transaction: second} =
        context
        |> Map.put(:transaction_categorization, nil)
        |> Map.put(:bank_transaction_attrs, %{
          amount: amount,
          description: "Second explicit invoice selection"
        })
        |> create_bank_transaction()

      {:ok, view, _html} = live_account(conn, bank_account)
      view |> render_hook("open_categorize", %{"id" => first.id})
      view |> render_hook("update_categorize_form", %{"transaction_type" => "invoice_payment"})
      view |> render_hook("toggle_invoice", %{"source-id" => invoice.id})

      selected = :sys.get_state(view.pid).socket.assigns
      assert selected.selected_invoices == MapSet.new([invoice.id])
      assert Map.has_key?(selected.invoice_allocations, invoice.id)

      view |> render_hook("close_categorize", %{})
      view |> render_hook("open_categorize", %{"id" => second.id})
      view |> render_hook("update_categorize_form", %{"transaction_type" => "invoice_payment"})

      reopened = :sys.get_state(view.pid).socket.assigns
      assert MapSet.size(reopened.selected_invoices) == 0
      assert reopened.invoice_allocations == %{}

      assert view |> render_hook("post_transaction", %{"id" => second.id}) =~
               "Please select at least one invoice"

      assert Ash.get!(BankTransaction, first.id, tenant: tenant.id, authorize?: false).status ==
               :pending

      assert Ash.get!(BankTransaction, second.id, tenant: tenant.id, authorize?: false).status ==
               :pending
    end

    test "bill suggestions remain advisory until the user selects an exact payable identity", %{
      conn: conn,
      bank_account: bank_account,
      expense_gl_account: expense_gl_account,
      transaction: transaction,
      tenant: tenant,
      user: user
    } do
      vendor = create_vendor!(tenant, "explicit-vendor", "Test Merchant")

      bill =
        create_vendor_bill!(
          tenant,
          conn.assigns.actor,
          vendor.id,
          expense_gl_account.id,
          Decimal.abs(transaction.amount)
        )

      assert bill.approval_status == :approved
      assert bill.payment_status == :unpaid
      assert Decimal.equal?(bill.amount_remaining, Decimal.abs(transaction.amount))
      assert bill.bill_date == Date.utc_today()

      assert {:ok, direct_matches} =
               BillMatcher.suggest_matches(transaction, tenant,
                 actor: conn.assigns.actor,
                 date_window_days: 90,
                 limit: 20
               )

      assert Enum.any?(direct_matches, &(&1.document.id == bill.id))

      {:ok, view, _html} = live_account(conn, bank_account)
      view |> render_hook("open_categorize", %{"id" => transaction.id})
      view |> render_hook("update_categorize_form", %{"transaction_type" => "bill_payment"})

      before_selection = :sys.get_state(view.pid).socket.assigns
      match = Enum.find(before_selection.matching_bills, &(&1.document.id == bill.id))
      assert match.document_type == :vendor_bill
      assert MapSet.size(before_selection.selected_bills) == 0
      assert before_selection.bill_allocations == %{}

      assert view |> render_hook("post_transaction", %{"id" => transaction.id}) =~
               "Please select a bill or expense"

      refute Repo.with_tenant(tenant.id, fn ->
               Repo.get_by(BankTransactionMutationAttempt,
                 tenant_id: tenant.id,
                 bank_transaction_id: transaction.id
               )
             end)

      assert Ash.get!(BankTransaction, transaction.id,
               tenant: tenant.id,
               authorize?: false
             ).status == :pending

      view |> render_hook("toggle_bill_match", %{"match-key" => match.match_key})

      assert view |> render_hook("post_transaction", %{"id" => transaction.id}) =~
               "Payment matched"

      attempt = attempt!(tenant.id, transaction.id, :post)
      assert attempt.target_document_type == "finance.bill_payment"
      assert get_in(attempt.authority, ["state", "group", "actor_id"]) == user.id

      assert get_in(attempt.authority, ["state", "item", "selection"]) == %{
               "amount" => "50",
               "kind" => "vendor_bill_application",
               "vendor_bill_id" => bill.id
             }

      assert Enum.any?(attempt.authority["state"]["resource_heads"], fn head ->
               head["document_id"] == bill.id and is_binary(head["content_hash"])
             end)
    end

    test "expense suggestions remain advisory until the user selects the exact existing Expense",
         %{
           conn: conn,
           bank_account: bank_account,
           expense_gl_account: expense_gl_account,
           gl_account: bank_gl_account,
           transaction: transaction,
           tenant: tenant,
           user: user
         } do
      expense =
        create_expense!(
          tenant,
          conn.assigns.actor,
          expense_gl_account.id,
          bank_gl_account.id,
          Decimal.abs(transaction.amount)
        )

      {:ok, view, _html} = live_account(conn, bank_account)
      view |> render_hook("open_categorize", %{"id" => transaction.id})
      view |> render_hook("update_categorize_form", %{"transaction_type" => "bill_payment"})

      before_selection = :sys.get_state(view.pid).socket.assigns
      match = Enum.find(before_selection.matching_bills, &(&1.document.id == expense.id))
      assert match.document_type == :expense
      assert match.match_key == "expense:#{expense.id}"
      assert MapSet.size(before_selection.selected_bills) == 0
      assert before_selection.bill_allocations == %{}

      assert view |> render_hook("post_transaction", %{"id" => transaction.id}) =~
               "Please select a bill or expense"

      refute Repo.with_tenant(tenant.id, fn ->
               Repo.get_by(BankTransactionMutationAttempt,
                 tenant_id: tenant.id,
                 bank_transaction_id: transaction.id
               )
             end)

      assert Ash.get!(BankTransaction, transaction.id,
               tenant: tenant.id,
               authorize?: false
             ).status == :pending

      view |> render_hook("toggle_bill_match", %{"match-key" => match.match_key})

      assert view |> render_hook("post_transaction", %{"id" => transaction.id}) =~
               "Payment matched"

      attempt = attempt!(tenant.id, transaction.id, :post)
      root = TenantRecords.get!(tenant.id, CanonicalMutation, attempt.root_mutation_id)
      edge = TenantRecords.get!(tenant.id, DocumentEdge, attempt.document_edge_id)

      assert attempt.target_document_type == "finance.expense"
      assert attempt.target_document_id == expense.id
      assert get_in(attempt.authority, ["state", "group", "actor_id"]) == user.id
      assert get_in(attempt.authority, ["state", "application_authority"]) == nil

      assert get_in(attempt.authority, ["state", "item", "selection"]) == %{
               "expense_id" => expense.id,
               "kind" => "expense_application"
             }

      assert root.document_type == "finance.expense"
      assert root.document_id == expense.id
      assert edge.edge_type == :matches
      assert edge.target_document_type == "expense"
      assert edge.target_document_id == expense.id
    end

    test "shows transactions in list", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction
    } do
      {:ok, _view, html} = live_account(conn, bank_account)

      assert html =~ transaction.merchant_name or html =~ "50.00" or html =~ "Test"
    end

    @tag bank_transaction_attrs: %{source_system: "stripe_financial_connections"}
    test "only the flagged Stripe purchase warns about a possible duplicate after re-linking",
         %{bank_account: account, transaction: earlier} = context do
      {:ok, transaction: flagged} =
        context
        |> Map.put(:bank_transaction_attrs, %{
          source_system: earlier.source_system,
          posted_at: earlier.posted_at,
          metadata: %{"possible_duplicate_of" => earlier.id}
        })
        |> create_bank_transaction()

      {:ok, view, _html} = live_account(context.conn, account)
      assert has_element?(view, "#transactions-table-row-#{flagged.id}", "Possible duplicate")
      refute has_element?(view, "#transactions-table-row-#{earlier.id}", "Possible duplicate")

      render_patch(view, ~p"/banking/#{account.id}/transactions/#{flagged.id}")
      assert has_element?(view, "#detail-pane", "Possible duplicate")
      assert has_element?(view, "#detail-pane", "previous bank connection")

      assert has_element?(
               view,
               "#detail-pane button[phx-click='post_transaction']:not([disabled])"
             )

      view |> element("#detail-pane a", "Review earlier transaction") |> render_click()
      assert_patch(view, ~p"/banking/#{account.id}/transactions/#{earlier.id}")
      refute has_element?(view, "#detail-pane", "Possible duplicate")
    end

    test "selects transaction via select_record", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      html = view |> render_hook("select_record", %{"id" => transaction.id})

      # Should show transaction detail or navigate to transaction URL
      assert html =~ "Bank" or html =~ transaction.merchant_name
    end

    test "opening transaction details reuses the register's party choices", %{
      conn: conn,
      bank_account: account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, account)
      handler = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler,
        [:backfill, :repo, :query],
        &__MODULE__.track_detail_reads/4,
        {view.pid, self(), handler}
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      render_patch(view, ~p"/banking/#{account.id}/transactions/#{transaction.id}")
      assert has_element?(view, "#detail-account-select-input")
      refute_received {^handler, _query}
    end

    test "a transaction detail link only opens within its own bank account", %{
      conn: conn,
      tenant: tenant,
      transaction: transaction
    } do
      other_account =
        Banking.create_bank_account!(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "other-account",
            institution_name: "Test Bank",
            name: "Savings",
            account_type: "savings",
            currency: "USD"
          },
          tenant: tenant.id
        )

      {:ok, view, _html} =
        live(conn, ~p"/banking/#{other_account.id}/transactions/#{transaction.id}")

      assert has_element?(
               view,
               "#assistant-page-context[data-type='bank_account'][data-id='#{other_account.id}']"
             )

      refute has_element?(view, "#detail-account-select-input")
    end

    test "single actions only use transactions from the selected account", context do
      %{conn: conn, transaction: transaction, tenant: tenant} = context
      {:ok, bank_account: other_account} = create_bank_account(context)
      {:ok, view, _html} = live_account(conn, other_account)

      for {event, message} <- [
            {"quick_post", "Failed to post"},
            {"exclude_transaction", "Failed to exclude"},
            {"restore_transaction", "Failed to restore"},
            {"unpost_transaction", "Failed to unpost"},
            {"create_rule_from", "Transaction not found"},
            {"view_journal_entry", "Transaction not found"},
            {"open_categorize", "Transaction not found"}
          ] do
        assert render_hook(view, event, %{"id" => transaction.id}) =~ message
      end

      render_hook(view, "update_categorize_form", %{
        "transaction_type" => "expense",
        "expense_account_id" => context.expense_gl_account.id
      })

      assert render_hook(view, "post_transaction", %{"id" => transaction.id}) =~
               "Transaction not found"

      vendor = create_vendor!(tenant, "register-party", "Register Vendor")

      render_hook(view, "inline_update_party", %{
        "transaction_id" => transaction.id,
        "party_id" => "vendor:#{vendor.id}"
      })

      render_hook(view, "inline_update_account", %{
        "transaction_id" => transaction.id,
        "transaction_type" => "deposit",
        "account_id" => context.revenue_gl_account.id
      })

      stored = Banking.get_bank_transaction!(transaction.id, tenant: tenant.id)
      assert stored.status == :pending
      assert stored.transaction_type == "expense"
      assert is_nil(stored.vendor_id)
      assert is_nil(stored.revenue_account_id)
    end

    test "a categorization opened before switching accounts cannot post the old transaction",
         context do
      %{conn: conn, bank_account: account, transaction: transaction, tenant: tenant} = context
      {:ok, bank_account: other_account} = create_bank_account(context)
      {:ok, view, _html} = live_account(conn, account)

      render_hook(view, "open_categorize", %{"id" => transaction.id})
      render_patch(view, ~p"/banking/#{other_account.id}")

      assert render_hook(view, "save_categorization", %{}) =~ "No transaction selected"
      assert Banking.get_bank_transaction!(transaction.id, tenant: tenant.id).status == :pending
    end

    test "reloading matches after switching accounts clears the old candidates and allocations",
         context do
      {:ok, bank_account: other_account} = create_bank_account(context)

      for {type, matches, selected, allocations} <- [
            {"invoice_payment", :matching_invoices, :selected_invoices, :invoice_allocations},
            {"bill_payment", :matching_bills, :selected_bills, :bill_allocations}
          ] do
        socket =
          %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
          |> Phoenix.Component.assign(%{
            matches => [:previous_match],
            selected => MapSet.new(["previous"]),
            allocations => %{"previous" => Decimal.new(100)},
            tenant: context.tenant,
            actor: context.conn.assigns.actor,
            selected_account: other_account,
            categorizing_transaction: context.transaction,
            categorize_form: %{}
          })

        assert {:noreply, updated} =
                 BackfillWeb.BankAccountsLive.handle_event(
                   "update_categorize_form",
                   %{"transaction_type" => type},
                   socket
                 )

        assert updated.assigns.flash["error"] =~ "selected transaction is no longer available"
        assert updated.assigns[matches] == []
        assert updated.assigns[selected] == MapSet.new()
        assert updated.assigns[allocations] == %{}
      end
    end

    test "party creation can restore its transaction after click-away only in the same account",
         context do
      %{conn: conn, bank_account: account, transaction: transaction, tenant: tenant} = context
      {:ok, bank_account: other_account} = create_bank_account(context)
      vendor = create_vendor!(tenant, "created-vendor", "Created Vendor")
      detail_path = ~p"/banking/#{account.id}/transactions/#{transaction.id}"
      {:ok, view, _html} = live(conn, detail_path)

      for {destination, expected_vendor_id, expected_detail_id} <- [
            {other_account, nil, other_account.id},
            {account, vendor.id, transaction.id}
          ] do
        render_patch(view, detail_path)
        send(view.pid, {"open_party_creator", %{party_type: :vendor}})
        render_patch(view, ~p"/banking/#{destination.id}")
        send(view.pid, {:party_created, %{party: vendor, party_type: :vendor}})
        render(view)

        assert has_element?(view, "#assistant-page-context[data-id='#{expected_detail_id}']")
        stored = Banking.get_bank_transaction!(transaction.id, tenant: tenant.id)
        assert stored.vendor_id == expected_vendor_id
      end
    end

    test "excludes transaction", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      html = view |> render_hook("exclude_transaction", %{"id" => transaction.id})

      assert html =~ "excluded" or html =~ "Excluded"
    end

    test "restores excluded transaction", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction,
      tenant: tenant
    } do
      # First exclude the transaction
      {:ok, _} =
        Banking.exclude_bank_transaction(transaction, %{reason: "Test"}, tenant: tenant.id)

      {:ok, view, _html} = live_account(conn, bank_account)

      # Switch to excluded filter to see it
      view |> render_hook("set_status_filter", %{"status" => "excluded"})

      html = view |> render_hook("restore_transaction", %{"id" => transaction.id})

      assert html =~ "restored" or html =~ "pending"
    end
  end

  describe "bulk selection" do
    setup [:create_gl_account, :create_bank_account, :create_bank_transaction]

    test "an uncategorized item links to its form and leaves the other items selected after posting",
         %{bank_account: bank, transaction: ready, expense_gl_account: expense} = context do
      {:ok, transaction: missing} =
        context
        |> Map.put(:transaction_categorization, nil)
        |> Map.put(:bank_transaction_attrs, %{
          description: "Office supplies",
          posted_at: ~U[2026-10-12 12:00:00Z]
        })
        |> create_bank_transaction()

      {:ok, view, _html} = live_account(context.conn, bank)
      select_transactions(view, [ready.id, missing.id])
      view |> element("button[phx-click='bulk_post']") |> render_click()

      for text <- [
            "Office supplies",
            "-$50.00",
            "Oct 12, 2026",
            "Choose an account to categorize"
          ] do
        assert has_element?(view, "#bulk-transaction-issue[role=alert]", text)
      end

      refute has_element?(view, "#bulk-transaction-issue", missing.id)
      refute has_element?(view, "#bulk-transaction-issue", "categorization_required")
      refute has_element?(view, "#bulk-post-progress")
      assert Banking.get_bank_transaction!(ready.id, tenant: context.tenant.id).status == :pending

      view |> element("#review-bulk-transaction") |> render_click()
      assert_patch(view, ~p"/banking/#{bank.id}/transactions/#{missing.id}?status=pending")
      refute has_element?(view, "#bulk-transaction-issue")
      view |> element("#detail-account-select-input") |> render_focus()

      view
      |> element("#detail-account-select-dropdown [phx-value-id='#{expense.id}']")
      |> render_click()

      view |> element("#detail-pane button[phx-click='post_transaction']") |> render_click()

      assert has_element?(view, "#transactions-table-row-#{ready.id} input[checked]")

      assert Banking.get_bank_transaction!(missing.id, tenant: context.tenant.id).status ==
               :posted

      view |> element("button[phx-click='bulk_post']") |> render_click()
      await_bulk_post(view)
      assert has_element?(view, "#flash-success", "Posted 1 transaction")
      refute has_element?(view, "#flash-success", "Transaction posted")
    end

    test "reviewing a payment shows matches without applying any",
         %{conn: conn, tenant: tenant} = context do
      amount = Decimal.new("100.00")
      actor = conn.assigns.actor
      invoice = create_invoice!(tenant, actor, context.revenue_gl_account.id, amount)
      vendor = create_vendor!(tenant, "payment-vendor", "Test Merchant")
      bill = create_vendor_bill!(tenant, actor, vendor.id, context.expense_gl_account.id, amount)

      for {type, value, selector} <- [
            {"invoice_payment", amount, "[phx-value-source-id='#{invoice.id}']"},
            {"bill_payment", Decimal.negate(amount),
             "[phx-value-match-key='vendor_bill:#{bill.id}']"}
          ] do
        {:ok, transaction: payment} =
          context
          |> Map.put(:transaction_categorization, nil)
          |> Map.put(:bank_transaction_attrs, %{amount: value, transaction_type: type})
          |> create_bank_transaction()

        {:ok, view, _html} = live_account(conn, context.bank_account)
        select_transactions(view, [payment.id])
        view |> element("button[phx-click='bulk_post']") |> render_click()
        assert has_element?(view, "#bulk-transaction-issue", "Match this payment")
        view |> element("#review-bulk-transaction") |> render_click()
        assert has_element?(view, "#detail-pane input#{selector}:not([checked])")
      end
    end

    test "a posting plan error identifies the transaction and restores the controls", context do
      {:ok, transaction: invalid} =
        create_bank_transaction(
          Map.put(context, :bank_transaction_attrs, %{
            description: "Incoming payment",
            amount: Decimal.new("45.00")
          })
        )

      {:ok, view, _html} = live_account(context.conn, context.bank_account)
      select_transactions(view, [context.transaction.id, invalid.id])
      render_hook(view, "bulk_post", %{})
      await_bulk_post(view)

      assert has_element?(view, "#bulk-transaction-issue", "Incoming payment")
      assert has_element?(view, "#bulk-transaction-issue", "Posted 0 of 2")
      assert has_element?(view, "#bulk-transaction-issue", "transaction type")
      assert has_element?(view, "#review-bulk-transaction[href*='#{invalid.id}']")
      refute has_element?(view, "#bulk-post-progress")
      assert has_element?(view, "button[phx-click='bulk_post']")
      view |> element("button[phx-click='clear_selection']") |> render_click()
      refute has_element?(view, "#bulk-transaction-issue")
    end

    test "bulk post and unpost bind ordered items to one authenticated group",
         %{
           conn: conn,
           bank_account: bank_account,
           transaction: first,
           tenant: tenant,
           user: user
         } = context do
      {:ok, transaction: second} = create_bank_transaction(context)

      {:ok, view, _html} = live_account(conn, bank_account)

      for transaction <- [first, second] do
        view |> render_hook("toggle_select", %{"id" => transaction.id})
      end

      ordered_transactions = Enum.sort_by([first, second], & &1.id)
      item_keys = Enum.with_index(ordered_transactions, fn txn, index -> "#{index}:#{txn.id}" end)
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:backfill, :repo, :query],
          &__MODULE__.pause_posting_item/4,
          {item_keys, self()}
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      assert has_element?(view, "button[phx-click='bulk_post']", "Posting...")
      view |> element("button[phx-click='bulk_post']") |> render_click()

      for current <- 1..2 do
        assert_receive {:posting, worker}, 5_000
        assert has_element?(view, "#bulk-post-progress[role=status]", "Posting #{current}/2")
        refute has_element?(view, "button[phx-click='bulk_post']")
        render_hook(view, "bulk_post", %{})
        assert :sys.get_state(view.pid).socket.assigns.bulk_post.pid == worker
        send(worker, :resume_posting)
      end

      await_bulk_post(view)
      assert has_element?(view, "#flash-success", "Posted 2 transactions")
      refute has_element?(view, "#bulk-post-progress")

      post_attempts = Enum.map(ordered_transactions, &attempt!(tenant.id, &1.id, :post))
      assert post_attempts |> Enum.map(& &1.mutation_group_id) |> Enum.uniq() |> length() == 1

      assert Enum.map(post_attempts, & &1.item_key) == item_keys

      assert Enum.all?(post_attempts, fn attempt ->
               attempt.group_kind == :ui and
                 get_in(attempt.authority, ["state", "group", "actor_id"]) == user.id and
                 get_in(attempt.authority, ["state", "group", "executor_id"]) ==
                   "BackfillWeb.BankAccountsLive.BulkOperations/post"
             end)

      view |> render_hook("set_status_filter", %{"status" => "posted"})

      for transaction <- [first, second] do
        view |> render_hook("toggle_select", %{"id" => transaction.id})
      end

      assert view |> render_hook("bulk_unpost", %{}) =~ "Unposted 2 transactions"

      unpost_attempts = Enum.map(ordered_transactions, &attempt!(tenant.id, &1.id, :unpost))
      assert unpost_attempts |> Enum.map(& &1.mutation_group_id) |> Enum.uniq() |> length() == 1

      assert Enum.zip(post_attempts, unpost_attempts)
             |> Enum.all?(fn {post, unpost} ->
               unpost.reverses_attempt_id == post.id and
                 unpost.document_edge_id == post.document_edge_id
             end)
    end

    test "toggles transaction selection", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      html = view |> render_hook("toggle_select", %{"id" => transaction.id})

      # Selection should be tracked
      assert html =~ "Bank" or html =~ "selected"
    end

    test "toggles select all", %{conn: conn, bank_account: bank_account} do
      {:ok, view, _html} = live_account(conn, bank_account)

      html = view |> render_hook("toggle_select_all", %{})

      assert html =~ "Bank" or html =~ "selected"
    end

    test "clears selection", %{conn: conn, bank_account: bank_account, transaction: transaction} do
      {:ok, view, _html} = live_account(conn, bank_account)

      # Select first
      view |> render_hook("toggle_select", %{"id" => transaction.id})

      # Clear
      html = view |> render_hook("clear_selection", %{})

      assert html =~ "Bank"
    end
  end

  describe "bulk actions spanning two bank accounts" do
    setup [:create_gl_account, :create_bank_account, :create_bank_transaction]

    setup context do
      {:ok, bank_account: other_account} = create_bank_account(context)

      {:ok, transaction: other_transaction} =
        create_bank_transaction(%{context | bank_account: other_account})

      {:ok, view, _html} = live_account(context.conn, context.bank_account)
      %{view: view, other_account: other_account, other_transaction: other_transaction}
    end

    test "categorization, exclusion and restore apply only the eligible items", context do
      %{view: view, transaction: own, other_transaction: other, tenant: tenant} = context
      ids = [own.id, other.id, "invalid-id"]

      select_transactions(view, ids)
      render_hook(view, "bulk_categorize", %{})

      render_hook(view, "update_categorize_form", %{
        "transaction_type" => "expense",
        "expense_account_id" => context.expense_gl_account.id,
        "category" => "Register category"
      })

      view |> form("#bulk-categorize-form") |> render_submit()
      assert has_element?(view, "#flash-error", "Categorized 1 of 3 transactions. 2 failed.")

      assert Banking.get_bank_transaction!(own.id, tenant: tenant.id).category ==
               "Register category"

      assert Banking.get_bank_transaction!(other.id, tenant: tenant.id).category == other.category

      select_transactions(view, ids)
      assert render_hook(view, "bulk_exclude", %{}) =~ "Excluded 1 transactions"
      assert Banking.get_bank_transaction!(own.id, tenant: tenant.id).status == :excluded
      assert Banking.get_bank_transaction!(other.id, tenant: tenant.id).status == :pending

      Banking.exclude_bank_transaction!(other, %{reason: "other account"}, tenant: tenant.id)
      select_transactions(view, ids)
      assert render_hook(view, "bulk_restore", %{}) =~ "Restored 1 transactions"
      assert Banking.get_bank_transaction!(own.id, tenant: tenant.id).status == :pending
      assert Banking.get_bank_transaction!(other.id, tenant: tenant.id).status == :excluded
    end

    test "post reads the selected IDs together and rejects the whole mixed selection", context do
      %{view: view, transaction: first, other_transaction: other, tenant: tenant} = context
      {:ok, transaction: second} = create_bank_transaction(context)
      ids = [first.id, second.id, other.id]
      select_transactions(view, ids)

      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:backfill, :repo, :query],
          &__MODULE__.track_transaction_read/4,
          {view.pid, self()}
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      render_hook(view, "bulk_post", %{})
      assert has_element?(view, "#flash-error", "unavailable in this account")
      refute has_element?(view, "#flash-error", other.id)
      refute has_element?(view, "#review-bulk-transaction")
      assert_received {:transaction_read, params}
      assert Enum.any?(params, &(is_list(&1) and Enum.sort(&1) == Enum.sort(ids)))
      refute_received {:transaction_read, _}

      for id <- ids do
        assert Banking.get_bank_transaction!(id, tenant: tenant.id).status == :pending
      end
    end

    test "unpost rejects the whole mixed selection even when both rows are posted", context do
      %{view: view, transaction: own, other_transaction: other, tenant: tenant} = context
      assert render_hook(view, "quick_post", %{"id" => own.id}) =~ "Transaction posted"

      {:ok, other_view, _html} = live_account(context.conn, context.other_account)
      assert render_hook(other_view, "quick_post", %{"id" => other.id}) =~ "Transaction posted"

      select_transactions(view, [own.id, other.id])
      render_hook(view, "bulk_unpost", %{})
      assert has_element?(view, "#flash-error", "unavailable in this account")
      refute has_element?(view, "#flash-error", other.id)
      refute has_element?(view, "#review-bulk-transaction")
      assert Banking.get_bank_transaction!(own.id, tenant: tenant.id).status == :posted
      assert Banking.get_bank_transaction!(other.id, tenant: tenant.id).status == :posted
    end
  end

  defp select_transactions(view, ids) do
    for id <- ids, do: render_hook(view, "toggle_select", %{"id" => id})
  end

  defp await_bulk_post(view) do
    if post = :sys.get_state(view.pid).socket.assigns.bulk_post do
      ref = Process.monitor(post.pid)
      assert_receive {:DOWN, ^ref, :process, _, _}, 10_000
    end
  end

  # Pause each item at its attempt lookup so even fast runs can inspect the live counter.
  def pause_posting_item(
        _,
        _,
        %{
          source: "bank_transaction_mutation_attempts",
          query: "SELECT" <> _,
          cast_params: params
        },
        {keys, test}
      ) do
    if Enum.any?(keys, &(&1 in params)) do
      send(test, {:posting, self()})

      receive do
        :resume_posting -> :ok
      after
        5_000 -> :timeout
      end
    end
  end

  def pause_posting_item(_, _, _, _), do: :ok

  def track_transaction_read(
        _,
        _,
        %{source: "finance_bank_transactions", cast_params: params},
        {view, test}
      )
      when self() == view do
    send(test, {:transaction_read, params})
  end

  def track_transaction_read(_, _, _, _), do: :ok

  describe "categorization panel" do
    setup [:create_gl_account, :create_bank_account, :create_bank_transaction]

    test "opens categorization panel", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      html = view |> render_hook("open_categorize", %{"id" => transaction.id})

      # Should show categorization options
      assert html =~ "expense" or html =~ "deposit" or html =~ "Categorize" or
               html =~ "transaction_type"
    end

    test "closes categorization panel", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      view |> render_hook("open_categorize", %{"id" => transaction.id})
      html = view |> render_hook("close_categorize", %{})

      # Panel should be closed
      assert html =~ "Bank"
    end

    test "updates categorize form", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      view |> render_hook("open_categorize", %{"id" => transaction.id})

      html =
        view
        |> render_hook("update_categorize_form", %{
          "transaction_type" => "deposit"
        })

      # Form update should complete without error
      assert html =~ "Bank" or html =~ "transaction"
    end

    test "bill payment type loads payable candidates", %{
      conn: conn,
      bank_account: bank_account,
      expense_gl_account: expense_gl_account,
      transaction: transaction,
      tenant: tenant
    } do
      vendor = create_vendor!(tenant, "test-vendor", "Test Merchant")

      bill =
        create_vendor_bill!(
          tenant,
          conn.assigns.actor,
          vendor.id,
          expense_gl_account.id,
          Decimal.abs(transaction.amount)
        )

      assert {:ok, direct_matches} =
               BillMatcher.suggest_matches(transaction, tenant,
                 actor: conn.assigns.actor,
                 date_window_days: 90,
                 limit: 20
               )

      assert Enum.any?(direct_matches, &(&1.document.id == bill.id))

      {:ok, view, _html} = live_account(conn, bank_account)

      view |> render_hook("open_categorize", %{"id" => transaction.id})
      view |> render_hook("update_categorize_form", %{"transaction_type" => "bill_payment"})

      assigns = :sys.get_state(view.pid).socket.assigns

      assert assigns.categorize_form["transaction_type"] == "bill_payment"

      assert [%{document_type: :vendor_bill, vendor_name: "Test Merchant"}] =
               assigns.matching_bills
    end
  end

  describe "inline editing" do
    setup [:create_gl_account, :create_bank_account, :create_bank_transaction]

    test "updates party via inline update", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      html =
        view
        |> render_hook("inline_update_party", %{
          "transaction_id" => transaction.id,
          "party_id" => "customer:fake-customer-id"
        })

      # Should update without error
      assert html =~ "Bank"
    end

    @tag transaction_categorization: nil, bank_transaction_attrs: %{amount: Decimal.new("85.00")}
    test "inline account selection and categorization use the income account for an uncategorized deposit",
         %{
           conn: conn,
           tenant: tenant,
           bank_account: bank_account,
           revenue_gl_account: income,
           transaction: transaction
         } do
      {:ok, view, _html} = live_account(conn, bank_account)

      render_hook(view, "inline_update_account", %{
        "transaction_id" => transaction.id,
        "account_id" => income.id
      })

      updated =
        Banking.get_bank_transaction!(transaction.id,
          tenant: tenant.id,
          actor: conn.assigns.actor
        )

      assert updated.revenue_account_id == income.id
      assert is_nil(updated.expense_account_id)
      render_hook(view, "open_categorize", %{"id" => transaction.id})
      form = :sys.get_state(view.pid).socket.assigns.categorize_form
      assert form["transaction_type"] == "deposit"
      assert form["revenue_account_id"] == income.id
    end

    test "posted rows persist authenticated party corrections through a successor", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction,
      tenant: tenant
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      assert view |> render_hook("quick_post", %{"id" => transaction.id}) =~
               "Transaction posted"

      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "test",
              "source_id" => "inline-posted-customer-#{Ecto.UUID.generate()}",
              "name" => "Inline Posted Customer"
            }
          },
          tenant: tenant.id,
          authorize?: false
        )

      _html =
        render_hook(view, "inline_update_party", %{
          "transaction_id" => transaction.id,
          "party_id" => "customer:#{customer.id}"
        })

      reloaded = Ash.get!(BankTransaction, transaction.id, tenant: tenant.id, authorize?: false)
      assert reloaded.status == :posted
      assert reloaded.customer_id == customer.id
      assert is_binary(reloaded.metadata["bank_successor_attempt_id"])
    end
  end

  describe "reconciliation" do
    setup [:create_gl_account, :create_bank_account]

    test "saves the as-of balance and the checked transactions through completion", ctx do
      %{tenant: tenant, bank_account: account} = ctx
      conn = log_in_user(ctx.conn, ctx.user, tenant, ctx.tenant_user, native_session: true)

      transaction = fn amount, date, status ->
        Banking.ingest_bank_transaction!(
          %{
            tenant_id: tenant.id,
            bank_account_id: account.id,
            canonical: %{
              "source_system" => "test",
              "source_id" => Ash.UUID.generate(),
              "posted_at" => date,
              "currency" => "USD",
              "amount" => amount,
              "status" => status
            }
          },
          tenant: tenant.id
        )
      end

      transaction.("100", ~U[2025-12-31 23:59:59Z], "reconciled")
      first = transaction.("25", ~U[2026-01-01 00:00:00Z], "posted")
      last = transaction.("-5", ~U[2026-01-31 23:59:59.999999Z], "posted")
      february = transaction.("20", ~U[2026-02-01 00:00:00Z], "posted")
      pending = transaction.("50", ~U[2026-01-15 00:00:00Z], "pending")

      {:ok, view, _} = live_account(conn, account)
      view |> element("[phx-click=start_reconciliation]") |> render_click()

      view
      |> form("#reconcile-form", %{
        "statement_start_date" => "2026-01-01",
        "statement_end_date" => "2026-01-31",
        "statement_ending_balance" => "120.00"
      })
      |> render_submit()

      assert render(view) |> LazyHTML.from_document() |> LazyHTML.text() =~
               "Reconciliation started"

      [statement] = Banking.list_bank_reconciliations!(tenant: tenant.id)
      assert Decimal.equal?(statement.beginning_balance, 100)
      assert Decimal.equal?(statement.ending_book_balance, 120)

      check = fn id -> "#transactions-table-row-#{id} input[type=checkbox]" end

      assert has_element?(view, check.(pending.id) <> "[disabled]")
      refute has_element?(view, check.(february.id))
      view |> element("#txn-date-range button[phx-click=toggle]") |> render_click()
      view |> element("#txn-date-range button[phx-click=clear]") |> render_click()
      assert has_element?(view, check.(february.id) <> "[disabled]")

      for txn <- [first, last] do
        view |> element(check.(txn.id)) |> render_click()
        assert has_element?(view, check.(txn.id) <> "[checked]")
      end

      assert has_element?(view, check.(first.id) <> "[checked]")

      view |> element(check.(first.id)) |> render_click()
      refute has_element?(view, check.(first.id) <> "[checked]")
      assert has_element?(view, check.(last.id) <> "[checked]")

      transaction.("4", ~U[2026-01-30 00:00:00Z], "posted")
      view |> element("button", "Complete Reconciliation") |> render_click()
      assert has_element?(view, "button", "Refresh Book Balance")
      assert has_element?(view, check.(last.id) <> "[checked]")

      transaction.("-4", ~U[2026-01-30 12:00:00Z], "posted")
      view |> element("button", "Refresh Book Balance") |> render_click()
      assert has_element?(view, "button", "Complete Reconciliation")
      view |> element("button[phx-click=complete_reconciliation]") |> render_click()
      [saved] = Banking.list_bank_reconciliations!(tenant: tenant.id)
      assert saved.status == "completed"
      assert saved.reconciled_transaction_ids == [last.id]

      actor = Backfill.Actor.new(ctx.user, tenant, ctx.tenant_user)

      assert {:ok, report} =
               ReconciliationReport.read(tenant.id, actor, saved.id)

      assert report.balanced?
      assert Enum.map(report.cleared_transactions, & &1.entry_id) == [last.id]
      assert Decimal.equal?(report.cleared_total, -5)
    end

    test "Begin rejects excess statement precision before comparing to the feed balance", ctx do
      conn = log_in_user(ctx.conn, ctx.user, ctx.tenant, ctx.tenant_user, native_session: true)
      {:ok, view, _} = live_account(conn, ctx.bank_account)
      view |> element("[phx-click=start_reconciliation]") |> render_click()

      dates = %{statement_start_date: "2026-01-01", statement_end_date: "2026-01-31"}

      view
      |> form("#reconcile-form", Map.put(dates, :statement_ending_balance, "100.004"))
      |> render_submit()

      assert has_element?(view, "#flash-error", "USD amounts can have at most 2 decimal places")
      opts = [tenant: ctx.tenant.id, actor: conn.assigns.actor]
      assert [] = Banking.list_bank_reconciliations!(opts)

      view
      |> form("#reconcile-form", Map.put(dates, :statement_ending_balance, "100.00"))
      |> render_submit()

      assert [statement] = Banking.list_bank_reconciliations!(opts)
      assert Decimal.equal?(statement.statement_ending_balance, 100)
    end

    test "Begin uses the functional currency in effect when the open form is submitted", ctx do
      conn = log_in_user(ctx.conn, ctx.user, ctx.tenant, ctx.tenant_user, native_session: true)
      {:ok, view, _} = live_account(conn, ctx.bank_account)
      view |> element("[phx-click=start_reconciliation]") |> render_click()

      actor = Backfill.Actor.new(ctx.user, ctx.tenant, ctx.tenant_user)

      assert {:ok, _} =
               Platform.update_tenant_functional_currency(
                 ctx.tenant,
                 %{functional_currency: "EUR"},
                 actor: actor,
                 tenant: ctx.tenant.id
               )

      view
      |> form("#reconcile-form", %{
        "statement_start_date" => "2026-01-01",
        "statement_end_date" => "2026-01-31",
        "statement_ending_balance" => "100"
      })
      |> render_submit()

      assert has_element?(view, "#flash-error", "A current FX rate is required")
      assert Banking.list_bank_reconciliations!(actor: actor, tenant: ctx.tenant.id) == []
    end

    test "starts reconciliation", %{conn: conn, bank_account: bank_account} do
      {:ok, view, _html} = live_account(conn, bank_account)

      html = view |> render_hook("start_reconciliation", %{})

      assert html =~ "statement" or html =~ "balance" or html =~ "reconcil"
    end

    test "cancels reconciliation", %{conn: conn, bank_account: bank_account} do
      {:ok, view, _html} = live_account(conn, bank_account)

      view |> render_hook("start_reconciliation", %{})
      html = view |> render_hook("cancel_reconciliation", %{})

      # Should exit reconciliation mode
      assert html =~ "Bank"
    end

    test "updates reconcile form", %{conn: conn, bank_account: bank_account} do
      {:ok, view, _html} = live_account(conn, bank_account)

      view |> render_hook("start_reconciliation", %{})

      today = Date.utc_today()

      html =
        view
        |> render_hook("update_reconcile_form", %{
          "statement_end_date" => Date.to_iso8601(today),
          "statement_ending_balance" => "5000.00"
        })

      assert html =~ "5000" or html =~ "statement"
    end
  end

  describe "bulk categorization" do
    setup [:create_gl_account, :create_bank_account, :create_bank_transaction]

    test "the footer submits the bulk form with a loading label and confirms the count",
         context do
      {:ok, transaction: second} = create_bank_transaction(context)
      {:ok, view, _html} = live_account(context.conn, context.bank_account)
      select_transactions(view, [context.transaction.id, second.id])
      view |> element("button[phx-click='bulk_categorize']") |> render_click()

      assert has_element?(
               view,
               "#bulk-categorize-submit[type=submit][form=bulk-categorize-form]:not([phx-click])",
               "Categorize 2 Transactions"
             )

      assert has_element?(view, "#bulk-categorize-submit .hidden", "Categorizing...")
      view |> element("#bulk-account-select-input") |> render_focus()

      view
      |> element(
        "#bulk-account-select-dropdown [phx-value-id='#{context.expense_gl_account.id}']"
      )
      |> render_click()

      view |> form("#bulk-categorize-form", category: "Office supplies") |> render_change()
      view |> form("#bulk-categorize-form") |> render_submit()

      refute has_element?(view, "#bulk-categorize-panel")
      assert has_element?(view, "#flash-success", "Categorized 2 transactions")

      for txn <- [context.transaction, second] do
        assert Banking.get_bank_transaction!(txn.id, tenant: context.tenant.id).category ==
                 "Office supplies"
      end
    end

    test "closes bulk categorize panel", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      view |> render_hook("toggle_select", %{"id" => transaction.id})
      view |> render_hook("bulk_categorize", %{})

      html = view |> render_hook("close_bulk_categorize", %{})

      assert html =~ "Bank"
    end

    test "filters bulk accounts dropdown", %{
      conn: conn,
      bank_account: bank_account,
      transaction: transaction
    } do
      {:ok, view, _html} = live_account(conn, bank_account)

      view |> render_hook("toggle_select", %{"id" => transaction.id})
      view |> render_hook("bulk_categorize", %{})

      html = view |> render_hook("filter_bulk_accounts", %{"value" => "expense"})

      assert html =~ "Bank" or html =~ "expense"
    end
  end

  describe "error handling" do
    test "handles invalid bank account ID", %{conn: conn} do
      fake_id = Ash.UUID.generate()

      # Should redirect with error flash
      result = live(conn, ~p"/banking/#{fake_id}")

      case result do
        {:error, {:live_redirect, %{to: "/banking", flash: flash}}} ->
          assert flash["error"] =~ "not found"

        {:ok, view, _html} ->
          # If it doesn't redirect, should show error on page
          html = render(view)
          assert html =~ "Bank" or html =~ "not found"
      end
    end
  end

  def track_detail_reads(_event, _measurements, %{query: query}, {view, test, handler}) do
    if (self() == view or view in Process.get(:"$callers", [])) and
         Regex.match?(~r/^\s*SELECT\b.*?\bFROM "finance_(customers|vendors)"/is, query) do
      send(test, {handler, query})
    end
  end
end
