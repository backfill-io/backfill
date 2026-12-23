# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Vendors.Controller do
  @moduledoc """
  API controller for vendor management.
  """
  use BackfillWeb, :controller

  alias BackfillWeb.Api.PartyResponse

  plug(
    BackfillWeb.Plugs.RequireScope,
    [scope: "finance:write"] when action in [:create, :update, :delete]
  )

  plug(BackfillWeb.Plugs.Idempotency, replay_filter: &PartyResponse.replay/2)

  import Ash.Query
  import Backfill.MapUtils, only: [maybe_put: 3]

  alias Backfill.Contracts.Surface.Vendor, as: Contract
  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.Vendor
  alias BackfillWeb.Api.ControllerHelpers, as: H

  action_fallback(BackfillWeb.Api.FallbackController)

  @sort_fields %{
    "created_at" => :inserted_at,
    "name" => :name,
    "updated_at" => :updated_at
  }

  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    pagination_params = %{limit: limit, offset: offset} = H.pagination_params(params)

    with {:ok, sort} <- H.sort_param(params, @sort_fields, inserted_at: :desc) do
      query =
        Vendor
        |> maybe_filter_name(params["name"])
        |> sort(inserted_at: :desc)
        |> offset(offset)
        |> limit(limit)
        |> H.apply_sort(sort)

      {records, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      public = Enum.map(records, &PartyResponse.public_vendor(&1, actor))

      conn
      |> put_status(:ok)
      |> json(H.serialize_list(public, Contract, pagination))
    end
  end

  def show(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Vendor
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Vendor not found"}}

      {:ok, record} ->
        render_vendor(conn, :ok, record)

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch vendor"}}
    end
  end

  def create(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, ingest_params} <- H.build_ingest_params(params, Contract, tenant_id),
         {:ok, record} <-
           Ledger.create_canonical_vendor(ingest_params, tenant: tenant_id, actor: actor) do
      render_vendor(conn, :created, record)
    else
      {:error, {:invalid_payload, errors}} -> invalid_vendor(errors)
      {:error, error} -> invalid_vendor(H.format_ash_error(error))
    end
  end

  def update(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Vendor
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Vendor not found"}}

      {:ok, record} ->
        update_attrs =
          %{}
          |> maybe_put(:name, params["name"])
          |> maybe_put(:email, params["email"])
          |> maybe_put(:phone, params["phone"])
          |> maybe_put(:currency, params["currency"])
          |> maybe_put(:company_name, params["company_name"])
          |> maybe_put(:default_expense_account_id, params["default_expense_account_id"])
          |> maybe_put(:accounts_payable_account_id, params["accounts_payable_account_id"])
          |> H.put_list_param(:category_ids, params["category_ids"])
          |> maybe_put(:metadata, params["metadata"])
          |> maybe_put(:address, params["address"])

        case Ash.update(record, update_attrs, action: :update, actor: actor, tenant: tenant_id) do
          {:ok, updated} ->
            render_vendor(conn, :ok, updated)

          {:error, error} ->
            invalid_vendor(H.format_ash_error(error))
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch vendor"}}
    end
  end

  def delete(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Vendor
         |> filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "Vendor not found"}}

      {:ok, record} ->
        case Ash.destroy(record, actor: actor, tenant: tenant_id) do
          :ok ->
            conn
            |> put_status(:ok)
            |> json(H.serialize_deleted(id, Contract))

          {:error, _} ->
            {:error, {:server_error, "Failed to delete vendor"}}
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch vendor"}}
    end
  end

  defp render_vendor(conn, status, vendor) do
    public = PartyResponse.public_vendor(vendor, conn.assigns.actor)
    conn |> put_status(status) |> json(H.serialize_record(public, Contract))
  end

  defp invalid_vendor(errors),
    do: {:error, {:invalid_payload, PartyResponse.field_errors(errors)}}

  defp maybe_filter_name(query, nil), do: query
  defp maybe_filter_name(query, name), do: filter(query, contains(name, ^name))
end
