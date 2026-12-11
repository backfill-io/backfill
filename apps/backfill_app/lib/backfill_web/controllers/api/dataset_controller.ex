# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.DatasetController do
  @moduledoc """
  API controller for Dataset endpoints.

  Provides external access to saved views as consumable datasets. Used by
  external tools like Google Sheets, Aleph/Mosaic, and notebooks to query
  Backfill data with stable, versioned schemas.

  All endpoints require API authentication via a Bearer API token.

  ## Endpoints

    - `GET /v1/datasets` - List all saved views as datasets
    - `GET /v1/datasets/:id` - Get dataset metadata and JSON Schema
    - `GET /v1/datasets/:id/data` - Get paginated data (JSON or CSV)
    - `POST /v1/datasets/:id/export` - Create a CSV export

  ## Query Parameters for /data

    - `format` - Output format: "json" (default) or "csv"
    - `limit` - Max rows to return (default: 100, max: 1000)
    - `offset` - Number of rows to skip (default: 0)
  """
  use BackfillWeb, :controller

  require Logger

  plug(BackfillWeb.Plugs.RequireScope, scope: "reports:read")

  plug(BackfillWeb.Plugs.Idempotency)

  alias Backfill.Domains.Platform
  alias Backfill.SavedViews.DatasetExecutor
  alias BackfillWeb.CsvExportDownloadController, as: ExportDownloads

  action_fallback(BackfillWeb.Api.FallbackController)

  @doc """
  GET /v1/datasets

  Lists all saved views as datasets for the current tenant.

  Query params:
    - scope (optional): Filter by scope (e.g., "invoices", "ledger_entries")

  Returns array of dataset summaries.
  """
  def index(conn, params) do
    tenant = conn.assigns.current_tenant

    views =
      case params do
        %{"scope" => scope} when is_binary(scope) ->
          scope_atom = String.to_existing_atom(scope)
          Platform.list_saved_views_for_scope!(scope_atom, tenant: tenant.id)

        _ ->
          Platform.list_saved_views!(tenant: tenant.id)
      end

    datasets = Enum.map(views, &serialize_dataset_summary/1)

    conn
    |> put_status(:ok)
    |> json(%{"object" => "list", "data" => datasets})
  rescue
    ArgumentError ->
      {:error, {:invalid_payload, %{scope: "invalid scope value"}}}
  end

  @doc """
  GET /v1/datasets/:id

  Returns dataset metadata including JSON Schema for the scope.
  """
  def show(conn, %{"id" => id}) do
    tenant = conn.assigns.current_tenant

    case Platform.get_saved_view(id, tenant: tenant.id) do
      {:ok, view} ->
        schema = DatasetExecutor.json_schema_for_scope(view.scope)

        conn
        |> put_status(:ok)
        |> json(%{
          "id" => view.id,
          "object" => "dataset",
          "data" => %{
            "name" => view.name,
            "description" => view.description,
            "scope" => view.scope,
            "schema_version" => view.schema_version,
            "filters" => view.filters,
            "sort" => view.sort,
            "columns" => view.columns,
            "temporal_params" => view.temporal_params,
            "is_default" => view.is_default,
            "created_at" => view.inserted_at,
            "updated_at" => view.updated_at,
            "json_schema" => schema
          }
        })

      {:error, reason} ->
        if dataset_not_found?(reason) do
          {:error, {:not_found, "Dataset not found"}}
        else
          {:error, reason}
        end
    end
  end

  @doc """
  GET /v1/datasets/:id/data

  Returns paginated data for the dataset.

  Query params:
    - format: "json" (default) or "csv"
    - limit: Max rows (default: 100, max: 1000)
    - offset: Skip rows (default: 0)
  """
  def data(conn, %{"id" => id} = params) do
    tenant = conn.assigns.current_tenant

    with {:ok, format} <- parse_format(params["format"]),
         {:ok, limit} <- parse_dataset_int(params["limit"], "limit", 100, min: 1, max: 1000),
         {:ok, offset} <- parse_dataset_int(params["offset"], "offset", 0, min: 0),
         {:ok, view} <- Platform.get_saved_view(id, tenant: tenant.id),
         {:ok, result} <- DatasetExecutor.execute(view, tenant.id, limit: limit, offset: offset) do
      case format do
        "csv" ->
          csv_content = DatasetExecutor.to_csv(view.scope, result.rows)

          conn
          |> put_resp_content_type("text/csv")
          |> put_resp_header(
            "content-disposition",
            "attachment; filename=\"#{slugify(view.name)}.csv\""
          )
          |> send_resp(:ok, csv_content)

        _ ->
          pagination = %{
            total_count: result.total_count,
            limit: limit,
            offset: offset,
            has_more: offset + length(result.rows) < result.total_count
          }

          # Include report-specific metadata if present
          meta =
            pagination
            |> maybe_add_report_meta(result, :as_of_date)
            |> maybe_add_report_meta(result, :balanced)

          conn
          |> put_status(:ok)
          |> json(%{
            "object" => "dataset_query",
            "data" => result.rows,
            "pagination" => pagination,
            "meta" => meta
          })
      end
    else
      {:error, :unsupported_scope} ->
        {:error, {:invalid_payload, %{scope: "unsupported scope for data export"}}}

      {:error, :period_required} ->
        {:error, {:invalid_payload, %{period_id: "period_id filter is required for this scope"}}}

      {:error, :period_not_found} ->
        {:error, {:invalid_payload, %{period_id: "accounting period not found"}}}

      {:error, {:invalid_payload, _errors}} = error ->
        error

      {:error, reason} ->
        if dataset_not_found?(reason) do
          {:error, {:not_found, "Dataset not found"}}
        else
          {:error, reason}
        end
    end
  end

  @doc """
  POST /v1/datasets/:id/export

  Creates a complete CSV export for the dataset.
  Returns export_id and download_url.
  """
  def export(conn, %{"id" => id}) do
    tenant = conn.assigns.current_tenant

    with {:ok, view} <- Platform.get_saved_view(id, tenant: tenant.id),
         {:ok, export_id, file_name, count} <- create_csv_export(view, conn.assigns.actor) do
      download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

      conn
      |> put_status(:created)
      |> json(%{
        "id" => export_id,
        "object" => "export",
        "data" => %{
          "download_url" => download_url,
          "dataset_id" => view.id,
          "dataset_name" => view.name,
          "row_count" => count
        }
      })
    else
      {:error, :unsupported_scope} ->
        {:error, {:invalid_payload, %{scope: "unsupported scope for export"}}}

      {:error, :period_required} ->
        {:error, {:invalid_payload, %{period_id: "period_id filter is required for this scope"}}}

      {:error, :period_not_found} ->
        {:error, {:invalid_payload, %{period_id: "accounting period not found"}}}

      {:error, reason} ->
        if dataset_not_found?(reason) do
          {:error, {:not_found, "Dataset not found"}}
        else
          {:error, reason}
        end
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp serialize_dataset_summary(view) do
    %{
      "id" => view.id,
      "object" => "dataset",
      "data" => %{
        "name" => view.name,
        "description" => view.description,
        "scope" => view.scope,
        "schema_version" => view.schema_version,
        "is_default" => view.is_default,
        "created_at" => view.inserted_at,
        "updated_at" => view.updated_at
      }
    }
  end

  defp maybe_add_report_meta(meta, result, key) do
    case Map.get(result, key) do
      nil -> meta
      value -> Map.put(meta, key, value)
    end
  end

  defp dataset_not_found?(%Ash.Error.Query.NotFound{}), do: true

  defp dataset_not_found?(%Ash.Error.Invalid{errors: errors}) do
    Enum.any?(errors, &dataset_not_found?/1)
  end

  defp dataset_not_found?(_reason), do: false

  defp parse_format(nil), do: {:ok, "json"}
  defp parse_format(format) when format in ["json", "csv"], do: {:ok, format}
  defp parse_format(_format), do: {:error, {:invalid_payload, %{format: "must be json or csv"}}}

  defp parse_dataset_int(nil, _field, default, _opts), do: {:ok, default}

  defp parse_dataset_int(value, field, _default, opts) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> validate_dataset_int(int, field, opts)
      _ -> {:error, {:invalid_payload, %{field => "must be an integer"}}}
    end
  end

  defp parse_dataset_int(value, field, _default, opts) when is_integer(value) do
    validate_dataset_int(value, field, opts)
  end

  defp parse_dataset_int(_value, field, _default, _opts) do
    {:error, {:invalid_payload, %{field => "must be an integer"}}}
  end

  defp validate_dataset_int(value, field, opts) do
    min = Keyword.fetch!(opts, :min)
    max = Keyword.get(opts, :max)

    cond do
      value < min ->
        {:error, {:invalid_payload, %{field => "must be greater than or equal to #{min}"}}}

      max && value > max ->
        {:error, {:invalid_payload, %{field => "must be less than or equal to #{max}"}}}

      true ->
        {:ok, value}
    end
  end

  defp slugify(name) when is_binary(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> String.slice(0, 50)
  end

  defp slugify(_), do: "dataset"

  defp create_csv_export(view, actor) do
    DatasetExecutor.export(view, actor, "dataset_#{slugify(view.name)}")
  rescue
    error ->
      Logger.error("Dataset CSV export failed: #{inspect(error.__struct__)}")
      {:error, {:server_error, "Unable to export dataset"}}
  end
end
