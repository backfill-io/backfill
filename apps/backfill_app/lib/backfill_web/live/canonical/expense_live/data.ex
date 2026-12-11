# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ExpenseLive.Data do
  @moduledoc """
  Data loading, filtering, sorting, grouping, and bulk action execution for ExpenseLive.

  All public functions accept a socket and return a socket (no tuple wrapping),
  except `execute_bulk_action/3` which returns a socket directly.
  """
  import Phoenix.LiveView, only: [put_flash: 3]
  import Phoenix.Component, only: [assign: 3]

  require Ash.Query

  alias Backfill.Documents.LinesPersistence
  alias Backfill.Domains.Finance
  alias Backfill.Finance.PurchasingList
  alias Backfill.Inbound.Finance.ExpenseWorkflow
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.Live.Canonical.DocumentLineItems

  # ============================================================================
  # Expense Loading
  # ============================================================================

  def export_query(socket) do
    Pagination.query(socket, &PurchasingList.expenses/4,
      vendor_id: socket.assigns[:vendor_filter],
      import_job_id: socket.assigns[:import_job_id]
    )
  end

  def load_expenses(socket) do
    tenant = socket.assigns.tenant

    Pagination.load(socket, export_query(socket), [expenses: []], fn socket, expenses ->
      expenses =
        Ash.load!(expenses, [:payment_account],
          tenant: tenant.id,
          actor: socket.assigns[:actor]
        )

      socket
      |> assign(:expenses, expenses)
    end)
  end

  def load_expense_detail(socket, expense_id) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    with {:ok, expense} <- Finance.get_expense(expense_id, tenant: tenant.id, actor: actor),
         {:ok, expense} <- Ash.load(expense, [:payment_account], tenant: tenant.id, actor: actor),
         {:ok, detail} <- DocumentDetail.load(expense.id, tenant.id) do
      detail_line_items = load_detail_line_items(expense, tenant.id)

      socket
      |> DocumentDetail.assign_detail(detail, :selected_expense, expense)
      |> assign(
        :page_title,
        "Expense • #{expense.expense_number || Formatting.truncate_id(expense.id)}"
      )
      |> assign(:detail_line_items, detail_line_items)
      |> assign(
        :expense_detail_calculation,
        DocumentTotalsSource.persisted_calculation(detail.payload)
      )
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Expenses")
        |> assign(:selected_expense, nil)
        |> assign(:detail_line_items, [])
        |> assign(:expense_detail_calculation, nil)
    end
  end

  defp load_detail_line_items(expense, tenant_id) do
    case LinesPersistence.load_lines_for_document(expense.id, tenant_id) do
      {:ok, [_ | _] = doc_lines} ->
        Enum.map(doc_lines, fn dl ->
          dims = dl.dimensions || %{}

          account_code =
            dims["expense_account_code"] ||
              resolve_account_name(dims["expense_account_id"], tenant_id)

          dl
          |> DocumentLineItems.to_detail_line_from_document_line()
          |> Map.put("expense_account_code", account_code)
        end)

      _ ->
        if expense.amount do
          [
            %{
              "description" => expense.description || "",
              "amount" => Decimal.to_string(expense.amount),
              "expense_account_code" => expense.expense_account_code
            }
          ]
        else
          []
        end
    end
  end

  defp resolve_account_name(nil, _tenant_id), do: nil

  defp resolve_account_name(account_id, tenant_id) do
    case Ash.get(Backfill.Resources.Finance.Account, account_id, tenant: tenant_id) do
      {:ok, account} -> account.name
      _ -> nil
    end
  end

  # ============================================================================
  # Account Loading
  # ============================================================================

  def load_expense_accounts(socket) do
    tenant = socket.assigns.tenant

    accounts =
      Backfill.Resources.Finance.Account
      |> Ash.Query.for_read(:read, %{}, actor: socket.assigns.actor, tenant: tenant.id)
      |> Ash.Query.filter(active == true and type in ["expense", "asset"])
      |> Ash.Query.sort(code: :asc)
      |> Ash.read!()

    options = AccountOptions.hierarchical_account_options(accounts)

    assign(socket, :expense_account_options, options)
  end

  def load_payment_account_options(socket) do
    options =
      AccountOptions.cash_account_options(socket.assigns.tenant.id, socket.assigns[:actor])

    assign(socket, :payment_account_options, options)
  end

  def group_records(records, nil), do: records

  def group_records(records, "account") do
    Enum.group_by(records, fn r -> r.expense_account_code || "Uncategorized" end)
  end

  def group_records(records, "approval_status") do
    Enum.group_by(records, fn r -> r.approval_status || "unknown" end)
  end

  def group_records(records, "month") do
    Enum.group_by(records, fn r ->
      case r.document_date || r.expense_date do
        %Date{} = d -> Calendar.strftime(d, "%B %Y")
        _ -> "Unknown"
      end
    end)
  end

  def group_records(records, _), do: records

  # ============================================================================
  # Bulk Action Execution
  # ============================================================================

  def execute_bulk_action(socket, action, expenses) when is_binary(action) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    case action do
      "approve" ->
        results =
          Enum.map(expenses, fn expense ->
            command_key = "#{socket.assigns.expense_bulk_command_key}:#{expense.id}"

            ExpenseWorkflow.perform_action(tenant, expense, :approve, %{},
              actor: actor,
              actor_provenance: bulk_provenance(:approve, command_key)
            )
          end)

        success_count = Enum.count(results, &match?({:ok, _}, &1))

        socket
        |> maybe_rotate_bulk_command(results, expenses)
        |> put_flash(:success, "Approved #{success_count} expense(s)")
        |> load_expenses()

      "reject" ->
        results =
          Enum.map(expenses, fn expense ->
            command_key = "#{socket.assigns.expense_bulk_command_key}:#{expense.id}"

            ExpenseWorkflow.perform_action(tenant, expense, :reject, %{},
              actor: actor,
              actor_provenance: bulk_provenance(:reject, command_key)
            )
          end)

        success_count = Enum.count(results, &match?({:ok, _}, &1))

        socket
        |> maybe_rotate_bulk_command(results, expenses)
        |> put_flash(:success, "Rejected #{success_count} expense(s)")
        |> load_expenses()

      "set_expense_account" ->
        account_id = socket.assigns.bulk_action_account_id
        account_code = find_account_name(socket.assigns.expense_account_options, account_id)

        results =
          Enum.map(expenses, fn expense ->
            command_key = "#{socket.assigns.expense_bulk_command_key}:#{expense.id}"

            ExpenseWorkflow.perform_action(
              tenant,
              expense,
              :categorize,
              %{expense_account_id: account_id, expense_account_code: account_code},
              actor: actor,
              actor_provenance: bulk_provenance(:categorize, command_key)
            )
          end)

        success_count = Enum.count(results, &match?({:ok, _}, &1))

        socket
        |> maybe_rotate_bulk_command(results, expenses)
        |> put_flash(:success, "Updated expense account on #{success_count} expense(s)")
        |> load_expenses()

      "set_payment_account" ->
        account_id = socket.assigns.bulk_action_account_id

        results =
          Enum.map(expenses, fn expense ->
            command_key = "#{socket.assigns.expense_bulk_command_key}:#{expense.id}"

            ExpenseWorkflow.perform_action(
              tenant,
              expense,
              :categorize,
              %{payment_account_id: account_id},
              actor: actor,
              actor_provenance: bulk_provenance(:categorize, command_key)
            )
          end)

        success_count = Enum.count(results, &match?({:ok, _}, &1))

        socket
        |> maybe_rotate_bulk_command(results, expenses)
        |> put_flash(:success, "Updated payment account on #{success_count} expense(s)")
        |> load_expenses()

      _ ->
        socket
    end
  end

  defp bulk_provenance(action, command_key) do
    [
      surface: :ui,
      action: action,
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.ExpenseLive.Data:bulk_#{action}"
    ]
  end

  defp maybe_rotate_bulk_command(socket, results, expenses) do
    if expenses != [] and Enum.all?(results, &match?({:ok, _}, &1)) do
      assign(socket, :expense_bulk_command_key, Ecto.UUID.generate())
    else
      socket
    end
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  def find_account_name(options, account_id) do
    case Enum.find(options, fn opt -> opt.id == account_id end) do
      %{full_name: full_name} -> full_name
      %{name: name} -> name
      _ -> nil
    end
  end
end
