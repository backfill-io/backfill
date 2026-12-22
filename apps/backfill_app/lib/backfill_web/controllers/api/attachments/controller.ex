# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Attachments.Controller do
  @moduledoc """
  API controller for record-level file attachments.

  Attachments are polymorphic: each belongs to a finance record identified by
  `record_type` (invoice, expense, vendor_bill, journal_entry, bank_transfer,
  and the other supported types) + `record_id`. All persistence,
  authorization, and inline-column syncing is delegated to
  `BackfillWeb.Attachments`.

  Files are sent as base64 JSON (`base64_content`). Note the request body is
  subject to the API's global parser limit (~8 MB), so REST uploads are
  effectively capped below the 10 MB decoded limit the core enforces.
  """
  use BackfillWeb, :controller

  plug(:require_write_scope when action in [:create, :delete])
  plug(BackfillWeb.Plugs.Idempotency)

  alias Backfill.Attachments.RecordTypes

  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.ResponseHelpers
  alias BackfillWeb.Attachments, as: Core
  alias BackfillWeb.DownloadHeaders
  alias BackfillWeb.Plugs.{BookkeepingScope, RequireScope}

  @object_name "attachment"
  @sort_fields %{
    "created_at" => "inserted_at",
    "filename" => "filename"
  }

  action_fallback(BackfillWeb.Api.FallbackController)

  defp require_write_scope(conn, _opts) do
    scope =
      if RecordTypes.valid_type?(conn.params["record_type"]),
        do: elem(RecordTypes.resource_and_write_perm(conn.params["record_type"]), 1),
        else: "finance:write"

    if action_name(conn) == :create and conn.params["record_type"] == "invoice" do
      BookkeepingScope.call(conn, :invoice_pdf)
    else
      RequireScope.call(conn, scope)
    end
  end

  @doc """
  GET /v1/attachments?record_type=invoice&record_id=UUID

  Lists all attachments for a record, most recent first.
  """
  def index(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    pagination_params = %{limit: limit, offset: offset} = H.pagination_params(params)

    with {:ok, sort} <- H.sort_param(params, @sort_fields, [{"inserted_at", :desc}]),
         {:ok, entries} <- Core.list(params["record_type"], params["record_id"], tenant_id, actor) do
      sorted_entries = H.sort_items(entries, sort)
      page_entries = Enum.slice(sorted_entries, offset, limit)
      pagination = H.pagination(pagination_params, length(sorted_entries), length(page_entries))

      conn
      |> put_status(:ok)
      |> json(%{
        "object" => "list",
        "data" => page_entries,
        "pagination" => pagination,
        "count" => length(sorted_entries)
      })
    else
      {:error, {:invalid_payload, _errors}} = error ->
        error

      {:error, reason} ->
        respond_error(conn, reason)
    end
  end

  @doc """
  POST /v1/attachments

  Attaches a base64-encoded file to a record.

  Body params: record_type, record_id, filename, content_type, base64_content,
  and optional kind, title, description, source.
  """
  def create(conn, params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    attrs = %{
      tenant_id: tenant_id,
      actor: actor,
      record_type: params["record_type"],
      record_id: params["record_id"],
      filename: params["filename"],
      content_type: params["content_type"],
      base64_content: params["base64_content"],
      kind: params["kind"],
      title: params["title"],
      description: params["description"],
      source: params["source"]
    }

    case Core.attach(attrs) do
      {:ok, %{attachment: attachment}} ->
        conn
        |> put_status(:created)
        |> json(%{
          "id" => attachment.id,
          "object" => @object_name,
          "data" => Core.entry(attachment)
        })

      {:error, reason} ->
        respond_error(conn, reason)
    end
  end

  @doc """
  GET /v1/attachments/:id?record_type=invoice&record_id=UUID&include_content=true

  Returns a single attachment's metadata, optionally with base64 content.
  """
  def show(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    with {:ok, entry} <-
           Core.get(params["record_type"], params["record_id"], id, tenant_id, actor),
         {:ok, entry} <- maybe_load_content(entry, params["include_content"]) do
      conn
      |> put_status(:ok)
      |> json(%{"id" => id, "object" => @object_name, "data" => entry})
    else
      {:error, reason} -> respond_error(conn, reason)
    end
  end

  @doc """
  GET /v1/attachments/:id/download?record_type=invoice&record_id=UUID

  Streams the raw file bytes with a download disposition.
  """
  # Bytes come from authenticated storage; MIME and filename values are sanitized above the sink.
  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  def download(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Core.download(params["record_type"], params["record_id"], id, tenant_id, actor) do
      {:ok, %{filename: filename, content_type: content_type, data: data}} ->
        conn
        # nil charset: binary downloads must not get "; charset=utf-8" appended.
        |> put_resp_content_type(DownloadHeaders.content_type(content_type), nil)
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_header(
          "content-disposition",
          ~s(attachment; filename="#{sanitize_header(filename)}")
        )
        |> send_resp(:ok, data)

      {:error, reason} ->
        respond_error(conn, reason)
    end
  end

  @doc """
  DELETE /v1/attachments/:id?record_type=invoice&record_id=UUID

  Deletes a specific attachment and enqueues storage cleanup.
  """
  def delete(conn, %{"id" => id} = params) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor

    case Core.delete(params["record_type"], params["record_id"], id, tenant_id, actor) do
      {:ok, attachment_id} ->
        conn
        |> put_status(:ok)
        |> json(%{"id" => attachment_id, "object" => @object_name, "deleted" => true})

      {:error, reason} ->
        respond_error(conn, reason)
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp maybe_load_content(entry, flag) when flag in [true, "true", "1"],
    do: Core.load_content(entry)

  defp maybe_load_content(entry, _flag), do: {:ok, entry}

  defp respond_error(conn, {:validation, message}),
    do: ResponseHelpers.validation_error(conn, message)

  defp respond_error(conn, {:not_found, message}),
    do: ResponseHelpers.not_found(conn, message)

  defp respond_error(conn, {:forbidden, message}) do
    conn
    |> put_status(:forbidden)
    |> json(
      ResponseHelpers.with_request_id(conn, %{
        status: "error",
        code: "forbidden",
        message: message
      })
    )
  end

  defp respond_error(conn, {:storage, _reason}),
    do: ResponseHelpers.server_error(conn, "Failed to read or write attachment storage")

  defp respond_error(conn, {:unexpected, %Ash.Error.Invalid{} = error}) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(
      ResponseHelpers.with_request_id(conn, %{
        status: "error",
        code: "validation_error",
        message: "Validation failed",
        errors: ResponseHelpers.format_ash_errors(error)
      })
    )
  end

  defp respond_error(conn, _reason),
    do: ResponseHelpers.server_error(conn)

  defp sanitize_header(nil), do: "download"

  defp sanitize_header(filename),
    do: filename |> Path.basename() |> String.replace(["\"", "\r", "\n"], "")
end
