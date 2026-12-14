# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.SalesOrders.Controller do
  @moduledoc """
  API controller for sales order management.
  """
  use BackfillWeb, :controller

  plug(
    BackfillWeb.Plugs.RequireScope,
    [scope: "finance:write"] when action in [:create, :update, :delete]
  )

  plug(BackfillWeb.Plugs.Idempotency)

  import Ash.Query

  alias Backfill.Domains.Procurement
  alias Backfill.Resources.Finance.SalesOrder
  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.SalesOrders.Projection, as: SalesOrdersControllerProjection
  alias BackfillWeb.Api.SalesOrders.Query, as: SalesOrdersControllerQuery
  alias BackfillWeb.Api.SalesOrders.Params, as: Params

  action_fallback(BackfillWeb.Api.FallbackController)
  @object_name "sales_order"
  @sort_fields %{
    "created_at" => :inserted_at,
    "issued_at" => :issued_at,
    "status" => :status,
    "updated_at" => :updated_at
  }

  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    pagination_params = %{limit: limit, offset: offset} = H.pagination_params(params)

    with {:ok, sort} <- H.sort_param(params, @sort_fields, issued_at: :desc),
         {:ok, query} <-
           SalesOrdersControllerQuery.build_index_query(params, %{limit: limit, offset: offset}) do
      query = H.apply_sort(query, sort)

      {records, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      conn
      |> put_status(:ok)
      |> json(
        H.serialize_projected_list(
          records,
          @object_name,
          fn record ->
            SalesOrdersControllerProjection.project_sales_order(record)
          end,
          pagination
        )
      )
    end
  end

  def show(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case SalesOrder
         |> filter(id == ^id)
         |> SalesOrdersControllerQuery.load_relationships()
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Sales order not found"}}

      {:ok, record} ->
        projection =
          SalesOrdersControllerProjection.project_sales_order(record)

        conn
        |> put_status(:ok)
        |> json(H.serialize_projected_record(record, @object_name, projection))

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch sales order"}}
    end
  end

  def create(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, attrs} <- Params.normalize_create_attrs(params, tenant_id, "api") do
      case Procurement.create_canonical_sales_order(attrs, tenant: tenant_id, actor: actor) do
        {:ok, record} ->
          render_sales_order(conn, :created, tenant_id, actor, record.id)

        {:error, error} ->
          {:error, {:invalid_payload, H.format_ash_error(error)}}
      end
    else
      {:error, errors} ->
        {:error, {:invalid_payload, errors}}
    end
  end

  def update(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case SalesOrder
         |> filter(id == ^id)
         |> Ash.Query.load(:document_lines)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Sales order not found"}}

      {:ok, record} ->
        update_attrs = Params.normalize_update_attrs(params)

        changeset =
          Ash.Changeset.for_update(record, :update, update_attrs, actor: actor, tenant: tenant_id)

        if record.document_lines != [] and
             Ash.Changeset.changing_attribute?(changeset, :total_amount) do
          errors = %{"total_amount" => ["conflicts with the saved line amounts"]}
          {:error, {:invalid_payload, errors}}
        else
          persist_update(conn, changeset, actor, tenant_id)
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch sales order"}}
    end
  end

  def delete(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case SalesOrder
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Sales order not found"}}

      {:ok, record} ->
        case delete_or_void_sales_order(record, actor, tenant_id) do
          :ok ->
            conn
            |> put_status(:ok)
            |> json(%{"id" => id, "object" => @object_name, "deleted" => true})

          {:error, {:lifecycle, error}} ->
            H.lifecycle_error(error)

          {:error, error} ->
            {:error, {:invalid_payload, H.format_ash_error(error)}}
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch sales order"}}
    end
  end

  defp persist_update(conn, changeset, actor, tenant_id) do
    case Ash.update(changeset, actor: actor, tenant: tenant_id) do
      {:ok, updated} ->
        render_sales_order(conn, :ok, tenant_id, actor, updated.id)

      {:error, error} ->
        {:error, {:invalid_payload, H.format_ash_error(error)}}
    end
  end

  defp render_sales_order(conn, status, tenant_id, actor, id) do
    case SalesOrder
         |> filter(id == ^id)
         |> SalesOrdersControllerQuery.load_relationships()
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Sales order not found"}}

      {:ok, record} ->
        conn
        |> put_status(status)
        |> json(
          H.serialize_projected_record(
            record,
            @object_name,
            SalesOrdersControllerProjection.project_sales_order(record)
          )
        )

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch sales order"}}
    end
  end

  defp delete_or_void_sales_order(
         %{status: :draft, approval_status: :draft} = record,
         actor,
         tenant_id
       ) do
    case Ash.destroy(record, actor: actor, tenant: tenant_id) do
      :ok -> :ok
      {:ok, _destroyed} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp delete_or_void_sales_order(record, actor, tenant_id) do
    case Ash.update(record, %{}, action: :void, actor: actor, tenant: tenant_id) do
      {:ok, _voided} -> :ok
      {:error, error} -> {:error, {:lifecycle, error}}
    end
  end
end
