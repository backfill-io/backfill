# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetExecutor do
  @moduledoc """
  Executes saved views and returns structured data for the Dataset API.

  Provides query execution, JSON Schema generation, and CSV conversion
  for each SavedView scope. Used by external tools (Google Sheets,
  Aleph/Mosaic, notebooks) to consume Backfill data.
  """

  import Ecto.Query

  alias Backfill.Csv.ExportFile
  alias Backfill.Permissions
  alias Backfill.Repo
  alias Backfill.SavedViews.DatasetComplexScopes
  alias Backfill.SavedViews.DatasetProjectionFilters
  alias Backfill.SavedViews.DatasetProjectionScopes
  alias Backfill.SavedViews.DatasetReportScopes
  alias Backfill.SavedViews.DatasetScopeRegistry

  @default_limit 100
  @max_limit 1000
  @export_max_limit 10_000

  @doc """
  Executes a saved view and returns structured data.

  Returns `{:ok, %{rows: [...], total_count: n}}` on success.

  Options:
    - `:limit` - Maximum rows to return (default: 100, max: 1000 for API, 10000 for exports)
    - `:offset` - Number of rows to skip (default: 0)
    - `:for_export` - If true, allows higher limit for CSV exports (default: false)
  """
  def execute(view, tenant_id, opts \\ []) do
    max_limit = if Keyword.get(opts, :for_export, false), do: @export_max_limit, else: @max_limit
    limit = min(Keyword.get(opts, :limit, @default_limit), max_limit)
    offset = Keyword.get(opts, :offset, 0)

    Repo.with_tenant(tenant_id, fn ->
      execute_scope(view, tenant_id, {:page, limit, offset})
    end)
  end

  @doc """
  Returns JSON Schema for a given scope.
  """
  def json_schema_for_scope(scope), do: DatasetScopeRegistry.json_schema_for_scope(scope)

  @doc """
  Export a saved view under the Dataset API's reports:read grant. Paged scopes
  use a database cursor. Statement reports run once and keep their summary rows.
  """
  def export(%{tenant_id: tenant_id} = view, actor, table) do
    if reports_access?(actor, tenant_id) do
      headers = csv_headers_for_scope(view.scope)

      ExportFile.write_query(table, headers, tenant_id, [trailing_newline?: false], fn ->
        csv_rows(view, headers)
      end)
    else
      {:error, :forbidden}
    end
  end

  defp csv_rows(view, headers) do
    with {:ok, %{rows: rows}} <- execute_scope(view, view.tenant_id, :stream) do
      {:ok, Stream.map(rows, &csv_row(&1, headers))}
    end
  end

  defp reports_access?(%Backfill.Actor{tenant: %{id: tenant_id}} = actor, tenant_id) do
    Permissions.has_permission?(actor, "reports:read") or
      Permissions.permission_matches?(actor.scopes || [], "reports:read")
  end

  defp reports_access?(_, _), do: false

  defp execute_scope(%{scope: scope} = view, tenant_id, mode) do
    case DatasetScopeRegistry.scope_mode(scope) do
      :paged ->
        {query, project} = Map.fetch!(scope_executors(), scope).(view.filters, tenant_id)

        query
        |> saved_sort(view)
        |> order_by([row], asc: row.id)
        |> read_rows(project, mode)

      :report ->
        with {:ok, report} <- Map.fetch!(scope_executors(), scope).(view.filters, tenant_id) do
          {:ok, %{report | rows: report_rows(report.rows, mode)}}
        end

      :unsupported ->
        {:error, :unsupported_scope}
    end
  end

  defp report_rows(rows, :stream), do: rows
  defp report_rows(rows, {:page, limit, offset}), do: Enum.slice(rows, offset, limit)

  defp read_rows(query, project, :stream) do
    size = ExportFile.batch_size()

    rows =
      query
      |> Repo.stream(max_rows: size)
      |> Stream.chunk_every(size)
      |> Stream.flat_map(project)

    {:ok, %{rows: rows}}
  end

  defp read_rows(query, project, {:page, limit, offset}) do
    total_count = Repo.aggregate(query, :count)
    records = query |> limit(^limit) |> offset(^offset) |> Repo.all()
    {:ok, %{rows: project.(records), total_count: total_count}}
  end

  # Only sort by exposed, persisted columns. Other scopes keep their default order.
  defp saved_sort(query, %{scope: scope, sort: %{"by" => by, "order" => order}})
       when order in ["asc", "desc"] do
    {_, resource} = query.from.source
    field = Enum.find(resource.__schema__(:fields), &(Atom.to_string(&1) == by))

    if field && by in csv_headers_for_scope(scope) do
      direction = if order == "desc", do: :desc, else: :asc
      prepend_order_by(query, ^[{direction, field}])
    else
      query
    end
  end

  defp saved_sort(query, _view), do: query

  defp scope_executors do
    %{
      documents: &DatasetComplexScopes.documents/2,
      ledger_entries: &DatasetComplexScopes.ledger_entries/2,
      ledger_trial_balance: &DatasetReportScopes.execute_trial_balance/2,
      ledger_income_statement: &DatasetReportScopes.execute_income_statement/2,
      ledger_balance_sheet: &DatasetReportScopes.execute_balance_sheet/2,
      invoices: &DatasetComplexScopes.invoices/2,
      quotes: projection_scope_executor(:quotes, &DatasetProjectionFilters.apply_quote_filters/2),
      credit_memos: &DatasetComplexScopes.credit_memos/2,
      payments: &DatasetComplexScopes.payments/2,
      refund_receipts: &DatasetComplexScopes.refund_receipts/2,
      bill_payments: &DatasetComplexScopes.bill_payments/2,
      transfers: &DatasetComplexScopes.transfers/2,
      deposits: &DatasetComplexScopes.deposits/2,
      sales_receipts: &DatasetComplexScopes.sales_receipts/2,
      purchase_orders:
        projection_scope_executor(
          :purchase_orders,
          &DatasetProjectionFilters.apply_purchase_order_filters/2
        ),
      vendor_bills: &DatasetComplexScopes.vendor_bills/2,
      vendor_credits:
        projection_scope_executor(
          :vendor_credits,
          &DatasetProjectionFilters.apply_vendor_credit_filters/2
        ),
      expenses: &DatasetComplexScopes.expenses/2,
      customers:
        projection_scope_executor(:customers, &DatasetProjectionFilters.apply_customer_filters/2),
      vendors:
        projection_scope_executor(:vendors, &DatasetProjectionFilters.apply_vendor_filters/2),
      accounts:
        projection_scope_executor(:accounts, &DatasetProjectionFilters.apply_account_filters/2),
      sales_orders:
        projection_scope_executor(
          :sales_orders,
          &DatasetProjectionFilters.apply_sales_order_filters/2
        ),
      items: projection_scope_executor(:items, &DatasetProjectionFilters.apply_item_filters/2)
    }
  end

  defp projection_scope_executor(scope, filter_fun) do
    fn filters, tenant_id ->
      DatasetProjectionScopes.query(scope, tenant_id, filters, filter_fun)
    end
  end

  @doc """
  Converts rows to CSV string for a given scope.
  """
  def to_csv(scope, rows) do
    headers = csv_headers_for_scope(scope)

    data_rows =
      Enum.map(rows, fn row ->
        Backfill.Csv.encode_row(csv_row(row, headers))
      end)

    [Backfill.Csv.encode_row(headers) | data_rows]
    |> Enum.join("\n")
  end

  # ============================================================================
  # CSV Helpers
  # ============================================================================

  defp csv_headers_for_scope(scope), do: DatasetScopeRegistry.csv_headers_for_scope(scope)

  defp csv_row(row, headers), do: Enum.map(headers, &value_for_header(row, &1))

  defp value_for_header(row, header) do
    case Map.fetch(row, header) do
      {:ok, value} -> csv_value(value)
      :error -> row |> Map.get(existing_atom(header)) |> csv_value()
    end
  end

  defp csv_value(value) when is_list(value), do: Enum.join(value, "|")
  defp csv_value(value), do: value

  defp existing_atom(header) do
    String.to_existing_atom(header)
  rescue
    ArgumentError -> nil
  end
end
