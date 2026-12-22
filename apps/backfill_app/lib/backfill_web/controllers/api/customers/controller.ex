# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Customers.Controller do
  @moduledoc """
  API controller for customer management.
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

  alias Backfill.Contracts.Surface.Customer, as: Contract
  alias Backfill.Domains.Finance
  alias Backfill.Resources.Finance.Customer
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
        Customer
        |> maybe_filter_name(params["name"])
        |> sort(inserted_at: :desc)
        |> offset(offset)
        |> limit(limit)
        |> H.apply_sort(sort)

      {records, pagination} =
        H.read_page!(query, pagination_params, actor: actor, tenant: tenant_id)

      public = Enum.map(records, &PartyResponse.public_customer(&1, actor))
      json(conn, H.serialize_list(public, Contract, pagination))
    end
  end

  def show(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, record} <- fetch_customer(id, tenant_id, actor) do
      render_customer(conn, :ok, record)
    end
  end

  def create(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    # The REST contract generates customer_id. Ingest uses source_id as its
    # upsert key, so keep that identity under server control on create.
    params = Map.drop(params, ["customer_id", "source_id"])

    with {:ok, ingest_params} <- H.build_ingest_params(params, Contract, tenant_id) do
      source_id = Map.fetch!(ingest_params.canonical, "customer_id")
      ingest_params = put_in(ingest_params, [:canonical, "source_id"], source_id)

      case Finance.create_canonical_customer(ingest_params,
             tenant: tenant_id,
             actor: actor
           ) do
        {:ok, record} ->
          render_customer(conn, :created, record)

        {:error, error} ->
          invalid_customer(H.format_ash_error(error))
      end
    else
      {:error, {:invalid_payload, errors}} -> invalid_customer(errors)
      error -> error
    end
  end

  def update(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, record} <- fetch_customer(id, tenant_id, actor) do
      update_attrs =
        %{}
        |> maybe_put(:name, params["name"])
        |> maybe_put(:company_name, params["company_name"])
        |> maybe_put(:email, params["email"])
        |> maybe_put(:phone, params["phone"])
        |> maybe_put(:currency, params["currency"])
        |> put_tax_exempt(params["tax_exempt"])
        |> maybe_put(:description, params["description"])
        |> maybe_put(:credit_limit, params["credit_limit"])
        |> maybe_put(:sales_rep_id, params["sales_rep_id"])
        |> maybe_put(:price_level_id, params["price_level_id"])
        |> H.put_list_param(:category_ids, params["category_ids"])
        |> maybe_put(:metadata, params["metadata"])
        |> maybe_put(:address, params["address"])
        |> maybe_put(:billing_address, params["billing_address"])
        |> maybe_put(:shipping_address, params["shipping_address"])

      case Ash.update(record, update_attrs, action: :update, actor: actor, tenant: tenant_id) do
        {:ok, updated} ->
          render_customer(conn, :ok, updated)

        {:error, error} ->
          invalid_customer(H.format_ash_error(error))
      end
    end
  end

  def delete(conn, %{"id" => id}) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, record} <- fetch_customer(id, tenant_id, actor) do
      case Ash.destroy(record, actor: actor, tenant: tenant_id) do
        :ok ->
          conn
          |> put_status(:ok)
          |> json(H.serialize_deleted(id, Contract))

        {:error, _} ->
          {:error, {:server_error, "Failed to delete customer"}}
      end
    end
  end

  defp render_customer(conn, status, customer) do
    public = PartyResponse.public_customer(customer, conn.assigns.actor)
    conn |> put_status(status) |> json(H.serialize_record(public, Contract))
  end

  defp invalid_customer(errors),
    do: {:error, {:invalid_payload, PartyResponse.field_errors(errors)}}

  defp put_tax_exempt(attrs, value) when is_boolean(value) do
    attrs
    |> Map.put(:tax_exempt, value)
    |> Map.put(:tax_exempt_status, if(value, do: :exempt, else: :none))
  end

  defp put_tax_exempt(attrs, value), do: maybe_put(attrs, :tax_exempt, value)

  defp fetch_customer(id, tenant_id, actor) do
    case Finance.get_canonical_customer(id,
           tenant: tenant_id,
           actor: actor,
           authorize?: true,
           not_found_error?: false
         ) do
      {:ok, nil} -> {:error, {:not_found, "Customer not found"}}
      {:ok, record} -> {:ok, record}
      {:error, _} -> {:error, {:server_error, "Failed to fetch customer"}}
    end
  end

  defp maybe_filter_name(query, nil), do: query
  defp maybe_filter_name(query, name), do: filter(query, contains(name, ^name))
end
