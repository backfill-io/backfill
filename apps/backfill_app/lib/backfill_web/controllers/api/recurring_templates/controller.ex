# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.RecurringTemplates.Controller do
  @moduledoc """
  API controller for recurring invoice and vendor bill schedules.
  """
  use BackfillWeb, :controller

  plug(BackfillWeb.Plugs.RequireScope, [scope: "finance:write"] when action in [:create])

  plug(BackfillWeb.Plugs.Idempotency)

  alias Ash.Query
  alias Backfill.Domains.Finance
  alias Backfill.Resources.Finance.RecurringTemplate
  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.RecurringTemplates.Params, as: RecurringTemplateParams

  require Query

  action_fallback(BackfillWeb.Api.FallbackController)

  @object_name "recurring_template"

  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    pagination_params = %{limit: limit, offset: offset} = H.pagination_params(params)
    opts = [tenant: tenant_id, actor: actor, authorize?: true]

    query =
      RecurringTemplate
      |> filter_entity_type(params["entity_type"])
      |> filter_active(params["active"])
      |> Query.sort(next_run_at: :asc_nils_last, id: :asc)

    with {:ok, total} <- Ash.count(query, opts),
         page_query = query |> Query.limit(limit) |> Query.offset(min(offset, total)),
         {:ok, page_records} <-
           Finance.list_recurring_templates(Keyword.put(opts, :query, page_query)) do
      conn
      |> put_status(:ok)
      |> json(
        H.serialize_runtime_list(
          page_records,
          @object_name,
          &RecurringTemplateParams.serialize/1,
          H.pagination(pagination_params, total, length(page_records))
        )
      )
    end
  end

  def create(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, attrs} <- RecurringTemplateParams.build_attrs(params),
         {:ok, template} <-
           Finance.create_recurring_template(attrs, tenant: tenant_id, actor: actor) do
      conn
      |> put_status(:created)
      |> json(
        H.serialize_runtime_record(
          template,
          @object_name,
          RecurringTemplateParams.serialize(template)
        )
      )
    else
      {:error, message} when is_binary(message) ->
        {:error, {:invalid_payload, %{"recurring_template" => message}}}

      {:error, error} ->
        {:error, {:invalid_payload, H.format_ash_error(error)}}
    end
  end

  defp filter_entity_type(query, nil), do: query

  defp filter_entity_type(query, type) when type in ["invoice", "vendor_bill"],
    do: Query.filter(query, entity_type == ^type)

  defp filter_entity_type(query, _type), do: Query.filter(query, false)

  defp filter_active(query, value) when value in [true, "true"],
    do: Query.filter(query, active == true)

  defp filter_active(query, value) when value in [false, "false"],
    do: Query.filter(query, active == false)

  defp filter_active(query, _value), do: query
end
