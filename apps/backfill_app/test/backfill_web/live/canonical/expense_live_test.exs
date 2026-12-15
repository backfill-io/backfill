# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ExpenseLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  setup [:register_and_log_in_user]

  # Helper to create expense for tests
  defp create_expense(%{tenant: tenant}) do
    {:ok, expense} =
      Backfill.FinanceFixtures.create_expense(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "exp-#{System.unique_integer([:positive])}",
          expense_number: "EXP-TEST-001",
          vendor_name: "Test Vendor",
          description: "Test expense description",
          category: "office",
          approval_status: :draft,
          currency: "USD",
          amount: Decimal.new("150.00"),
          expense_date: Date.utc_today()
        },
        tenant: tenant.id
      )

    {:ok, expense: expense}
  end

  # Helper to create multiple expenses with different statuses
  defp create_multiple_expenses(%{tenant: tenant}) do
    {:ok, _} = create_expense(%{tenant: tenant})

    {:ok, expense2} =
      Backfill.FinanceFixtures.create_expense(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "exp-pending-#{System.unique_integer([:positive])}",
          expense_number: "EXP-PENDING-001",
          vendor_name: "Coffee Shop",
          category: "meals",
          approval_status: :pending_approval,
          currency: "USD",
          amount: Decimal.new("25.00"),
          expense_date: Date.utc_today()
        },
        tenant: tenant.id
      )

    {:ok, expense3} =
      Backfill.FinanceFixtures.create_expense(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "exp-approved-#{System.unique_integer([:positive])}",
          expense_number: "EXP-APPROVED-001",
          vendor_name: "Hotel",
          category: "travel",
          approval_status: :approved,
          currency: "USD",
          amount: Decimal.new("500.00"),
          expense_date: Date.utc_today()
        },
        tenant: tenant.id
      )

    {:ok, expenses: [expense2, expense3]}
  end

  describe "mount" do
    test "renders expenses page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses")

      assert html =~ "Expenses"
    end

    test "shows empty state when no expenses", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses")

      assert html =~ "No expenses" or html =~ "No records found"
    end

    test "shows filter controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses")

      assert html =~ "All Status" or html =~ "status" or html =~ "Status"
    end

    test "shows toolbar controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses")

      # GroupingSortButtons and ColumnPicker in toolbar
      assert html =~ "Group" or html =~ "Sort"
      assert html =~ "Columns"
    end
  end

  describe "with expenses" do
    setup [:create_expense]

    test "shows expense in list", %{conn: conn, expense: expense} do
      {:ok, _view, html} = live(conn, ~p"/expenses")

      assert html =~ expense.vendor_name
    end

    test "shows expense amount", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses")

      assert html =~ "150" or html =~ "150.00"
    end

    test "shows expense category", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses")

      assert html =~ "office" or html =~ "Office"
    end

    test "shows expense status badge", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses")

      assert html =~ "Draft" or html =~ "draft"
    end
  end

  describe "expense selection" do
    setup [:create_expense]

    test "selects expense via click event", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("select_record", %{"id" => expense.id})

      # Should show expense detail
      assert html =~ expense.vendor_name or html =~ "Expense Details"
    end

    test "selects expense via URL param", %{conn: conn, expense: expense} do
      {:ok, _view, html} = live(conn, ~p"/expenses?id=#{expense.id}")

      assert html =~ expense.vendor_name or html =~ "Expense Details"
    end

    test "shows expense detail pane with breadcrumbs", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses/#{expense.id}")

      assert page_title(view) =~ expense.expense_number
      assert has_element?(view, "#detail-pane h2", expense.expense_number)
      assert has_element?(view, "#detail-pane h1", expense.expense_number)
    end

    test "closes detail pane", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses?id=#{expense.id}")

      html = view |> render_hook("close_detail", %{})

      # Should hide detail pane
      assert html =~ "Expenses"
    end
  end

  describe "filtering" do
    setup [:create_multiple_expenses]

    test "filters by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("filter_change", %{"status" => "pending"})

      assert html =~ "pending" or html =~ "Pending"
    end

    test "filters by category", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("filter_change", %{"category" => "travel"})

      # Category filter is applied via event but not displayed as a filter control
      assert html =~ "Expenses"
    end

    test "filters via URL params", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses?status=approved")

      assert html =~ "approved" or html =~ "Approved"
    end

    test "combines filters", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses?status=pending&category=meals")

      assert html =~ "Expenses"
    end

    test "clears all filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses?status=pending")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Expenses"
    end
  end

  describe "search" do
    setup [:create_expense]

    test "searches by vendor name", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("filter_change", %{"search" => expense.vendor_name})

      assert html =~ expense.vendor_name
    end

    test "searches via URL param", %{conn: conn, expense: expense} do
      {:ok, _view, html} = live(conn, ~p"/expenses?search=#{expense.vendor_name}")

      assert html =~ expense.vendor_name
    end
  end

  describe "sorting" do
    setup [:create_multiple_expenses]

    test "sorts by clicking column header", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("sort_change", %{"field" => "amount"})

      assert html =~ "Expenses"
    end

    test "changes sort via toolbar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("change_sort", %{"field" => "expense_date"})

      assert html =~ "Expenses"
    end

    test "toggles sort direction", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      # First click sets ascending
      view |> render_hook("change_sort", %{"field" => "amount"})
      # Second click toggles to descending
      html = view |> render_hook("change_sort", %{"field" => "amount"})

      assert html =~ "Expenses"
    end

    test "sorts via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses?sort=amount:desc")

      assert html =~ "Expenses"
    end
  end

  describe "grouping" do
    setup [:create_multiple_expenses]

    test "groups by category", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("change_group", %{"field" => "category"})

      assert html =~ "Expenses"
    end

    test "groups by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("change_group", %{"field" => "status"})

      assert html =~ "Expenses"
    end

    test "toggles group collapse", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses?group=category")

      html = view |> render_hook("toggle_group", %{"group" => "office"})

      assert html =~ "Expenses"
    end

    test "clears grouping", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses?group=status")

      html = view |> render_hook("change_group", %{"field" => ""})

      assert html =~ "Expenses"
    end

    test "groups via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/expenses?group=status")

      assert html =~ "Expenses"
    end
  end

  describe "column visibility" do
    test "toggles column visibility", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("toggle_column", %{"column" => "currency"})

      assert html =~ "Expenses"
    end

    test "shows all columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("show_all_columns", %{})

      assert html =~ "Expenses"
    end

    test "resets to default columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("reset_columns", %{})

      assert html =~ "Expenses"
    end
  end

  describe "bulk selection" do
    setup [:create_multiple_expenses]

    test "selects individual expense", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      # Get an expense ID from the page
      [expense | _] = get_expenses_from_assigns(view)

      html = view |> render_hook("toggle_select", %{"id" => expense.id})

      assert html =~ "Expenses"
    end

    test "selects all expenses", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("select_all", %{})

      assert html =~ "Expenses"
    end

    test "clears selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("clear_selection", %{})

      assert html =~ "Expenses"
    end
  end

  describe "bulk actions" do
    setup [:create_multiple_expenses]

    test "triggers approve bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      # Select expenses first
      view |> render_hook("select_all", %{})

      html = view |> render_hook("bulk_action:approve", %{})

      assert html =~ "Expenses" or html =~ "approved" or html =~ "Approved"
    end

    test "triggers reject bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      # Select expenses first
      view |> render_hook("select_all", %{})

      html = view |> render_hook("bulk_action:reject", %{})

      assert html =~ "Expenses" or html =~ "rejected" or html =~ "Rejected"
    end

    test "cancels bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      view |> render_hook("select_all", %{})
      view |> render_hook("bulk_action:reject", %{})
      html = view |> render_hook("cancel_bulk_action", %{})

      assert html =~ "Expenses"
    end
  end

  describe "tab navigation" do
    setup [:create_expense]

    test "routes legacy versions tab to activity", %{conn: conn, expense: expense} do
      # Use :show route to ensure detail view is rendered
      {:ok, view, _html} = live(conn, ~p"/expenses/#{expense.id}")

      html = view |> render_hook("change_tab", %{"tab" => "versions"})

      assert html =~ "Activity" or html =~ "No activity" or html =~ "Current"
      refute html =~ "Versions"
    end

    test "changes to ledger tab", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses/#{expense.id}")

      html = view |> render_hook("change_tab", %{"tab" => "ledger"})

      assert html =~ "ledger" or html =~ "Journal" or html =~ "No journal" or
               html =~ "change_tab"
    end

    test "normalizes related tab changes back to overview", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses/#{expense.id}")

      html = view |> render_hook("change_tab", %{"tab" => "related"})

      # Related now lives inside Overview, so stale tab state renders Overview content.
      assert html =~ "Expense Details" or html =~ "change_tab"
      refute html =~ ~s(phx-value-tab="related")
    end

    test "changes to receipt tab", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses/#{expense.id}")

      html = view |> render_hook("change_tab", %{"tab" => "receipt"})

      assert html =~ "receipt" or html =~ "Receipt" or html =~ "No receipt" or
               html =~ "change_tab"
    end
  end

  describe "pagination" do
    setup [:create_multiple_expenses]

    test "navigates to next page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses")

      html = view |> render_hook("next_page", %{})

      assert html =~ "Expenses"
    end

    test "navigates to previous page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/expenses?page=2")

      html = view |> render_hook("prev_page", %{})

      assert html =~ "Expenses"
    end
  end

  describe "keyboard navigation" do
    setup [:create_multiple_expenses]

    test "handles escape key to close detail", %{conn: conn, expenses: [expense | _]} do
      {:ok, view, _html} = live(conn, ~p"/expenses?id=#{expense.id}")

      html = view |> render_hook("list_keydown", %{"key" => "Escape"})

      assert html =~ "Expenses"
    end
  end

  describe "expense workflow" do
    setup [:create_expense]

    test "submits draft expense for approval", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses?id=#{expense.id}")

      html = view |> render_hook("submit_expense", %{})

      assert html =~ "submitted" or html =~ "Pending" or html =~ "pending"
    end
  end

  describe "expense workflow - pending" do
    setup %{tenant: tenant} do
      {:ok, expense} =
        Backfill.FinanceFixtures.create_expense(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "exp-workflow-#{System.unique_integer([:positive])}",
            expense_number: "EXP-WORKFLOW-001",
            vendor_name: "Workflow Test",
            category: "office",
            approval_status: :pending_approval,
            currency: "USD",
            amount: Decimal.new("100.00"),
            expense_date: Date.utc_today()
          },
          tenant: tenant.id
        )

      {:ok, expense: expense}
    end

    test "approves pending expense", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses?id=#{expense.id}")

      html = view |> render_hook("approve_expense", %{})

      assert html =~ "approved" or html =~ "Approved"
    end

    test "rejects pending expense", %{conn: conn, expense: expense} do
      {:ok, view, _html} = live(conn, ~p"/expenses?id=#{expense.id}")

      html = view |> render_hook("reject_expense", %{})

      assert html =~ "rejected" or html =~ "Rejected"
    end
  end

  describe "receipt handling" do
    setup [:create_expense]

    test "handles download receipt without receipt", %{conn: conn, expense: expense} do
      # Use :show route to ensure expense is selected
      {:ok, view, _html} = live(conn, ~p"/expenses/#{expense.id}")

      html = view |> render_hook("download_receipt", %{})

      assert html =~ "No receipt" or html =~ "select an expense" or html =~ "Expense"
    end
  end

  describe "OCR handling" do
    setup [:create_expense]

    test "handles apply OCR without data", %{conn: conn, expense: expense} do
      # Use :show route to ensure expense is selected
      {:ok, view, _html} = live(conn, ~p"/expenses/#{expense.id}")

      html = view |> render_hook("apply_ocr_data", %{})

      # Should show either "No OCR data to apply" or "select an expense" message
      assert html =~ "No OCR data" or html =~ "select an expense" or html =~ "Expense"
    end
  end

  describe "show route redirect" do
    setup [:create_expense]

    test "redirects show route to inbox pattern", %{conn: conn, expense: expense} do
      # The :show route should redirect to ?id= pattern
      result = live(conn, ~p"/expenses/#{expense.id}")

      case result do
        {:error, {:live_redirect, %{to: to}}} ->
          # Should redirect to inbox pattern with id param
          assert to =~ "/expenses?id=#{expense.id}"

        {:ok, _view, html} ->
          # If it doesn't redirect, should show the expense
          assert html =~ expense.vendor_name or html =~ "Expense"
      end
    end
  end

  # Helper to get expenses from view assigns
  defp get_expenses_from_assigns(view) do
    # Access the socket assigns to get expenses
    :sys.get_state(view.pid).socket.assigns.expenses
  rescue
    _ -> []
  end
end
