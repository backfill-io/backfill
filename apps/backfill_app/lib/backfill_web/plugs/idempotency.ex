# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Plugs.Idempotency do
  @moduledoc """
  Implements Idempotency-Key replay for authenticated API POST requests and
  the provenance-covered CreditMemo PUT route.

  Install after the controller's current scope checks. Replays return stored
  responses without running the action, so router-level placement bypasses
  controller authorization after a credential's scopes change.

  An optional `:replay_filter` receives the stored body and current actor
  before replay, including for responses saved by older releases.
  """
  import Plug.Conn

  alias Backfill.ApiClients
  alias Backfill.ApiClients.IdempotencyRecord
  alias BackfillWeb.Api.{ControllerHelpers, ResponseHelpers}

  @stored_response_headers ~w(content-type location)

  def init(opts), do: opts

  def call(%{method: "POST", request_path: "/v1/" <> _} = conn, opts) do
    idempotent_request(conn, opts)
  end

  def call(%{method: "PUT", path_info: ["v1", "credit_memos", _id]} = conn, opts) do
    idempotent_request(conn, opts)
  end

  def call(conn, _opts), do: conn

  defp idempotent_request(conn, opts) do
    case idempotency_key(conn) do
      {:ok, nil} ->
        conn

      {:ok, key} ->
        case request_body(conn) do
          {:ok, body} ->
            claim_or_replay(conn, key, body, opts)

          {:error, _} ->
            send_error(
              conn,
              :bad_request,
              "invalid_request_body",
              "Use a JSON request body for this operation."
            )
        end

      {:error, message} ->
        send_error(conn, :bad_request, "invalid_idempotency_key", message)
    end
  end

  defp idempotency_key(conn) do
    conn
    |> get_req_header("idempotency-key")
    |> ControllerHelpers.optional_idempotency_key()
  end

  defp claim_or_replay(conn, key, body, opts) do
    tenant_id = conn.assigns.current_tenant.id
    api_client_id = conn.assigns.api_client.id
    request = request_fingerprint(conn, body)

    case ApiClients.claim_idempotency_key(tenant_id, api_client_id, key, request) do
      {:ok, {:started, record}} ->
        capture_response(conn, record)

      {:ok, {:replay, record}} ->
        replay_response(conn, record, opts[:replay_filter])

      {:error, :different_request} ->
        send_error(
          conn,
          :conflict,
          "idempotency_key_conflict",
          "Idempotency-Key was already used with a different request."
        )

      {:error, :in_progress} ->
        send_error(
          conn,
          :conflict,
          "idempotency_key_in_progress",
          "Idempotency-Key is already processing. Retry after the first request completes."
        )
    end
  end

  defp request_body(conn) do
    case {conn.assigns[:raw_body], body_sensitive_write?(conn), conn.body_params} do
      {body, _, _} when is_binary(body) and body != "" ->
        {:ok, body}

      {_, true, %Plug.Conn.Unfetched{}} ->
        {:error, :unparsed}

      {_, true, params} when is_map(params) ->
        Jason.encode(params)

      _ ->
        {:ok, ""}
    end
  end

  defp request_fingerprint(conn, body) do
    content_type = conn |> get_req_header("content-type") |> List.first()

    fingerprint =
      [
        conn.method,
        conn.request_path,
        conn.query_string || "",
        content_type || "",
        Base.encode16(:crypto.hash(:sha256, body), case: :lower)
      ]
      |> Enum.join("\n")

    %{
      method: conn.method,
      path: conn.request_path,
      query_string: conn.query_string,
      request_hash: :crypto.hash(:sha256, fingerprint)
    }
  end

  defp body_sensitive_write?(%{method: "POST", path_info: ["v1", resource]})
       when resource in [
              "credit_memos",
              "sales_receipts",
              "refund_receipts",
              "deposits",
              "proposals"
            ],
       do: true

  defp body_sensitive_write?(%{method: "PUT", path_info: ["v1", "credit_memos", _id]}), do: true

  defp body_sensitive_write?(%{method: "POST", path_info: ["v1", "invoices", _id, action]})
       when action in ["approve", "post"],
       do: true

  defp body_sensitive_write?(_conn), do: false

  defp capture_response(conn, %IdempotencyRecord{} = record) do
    register_before_send(conn, fn conn ->
      body = IO.iodata_to_binary(conn.resp_body || "")

      _ =
        ApiClients.complete_idempotency_record(record, %{
          status: conn.status || 200,
          body: body,
          headers: stored_response_headers(conn)
        })

      put_resp_header(conn, "idempotency-replayed", "false")
    end)
  end

  # Records contain a prior response from this API and only replay allowlisted response headers.
  # sobelow_skip ["XSS.SendResp"]
  defp replay_response(conn, %IdempotencyRecord{} = record, filter) do
    stored = record.response_body || ""
    body = if filter, do: filter.(stored, conn.assigns.actor), else: stored

    # Replace stale sensitive bodies without expiring the key or repeating the write.
    if body != stored do
      ApiClients.complete_idempotency_record(record, %{
        status: record.response_status,
        headers: record.response_headers,
        body: body
      })
    end

    conn =
      record.response_headers
      |> Enum.reduce(conn, fn {name, value}, conn ->
        put_resp_header(conn, name, to_string(value))
      end)
      |> put_resp_header("idempotency-replayed", "true")

    conn
    |> send_resp(record.response_status || 200, body)
    |> halt()
  end

  defp stored_response_headers(conn) do
    conn.resp_headers
    |> Enum.filter(fn {name, _value} -> name in @stored_response_headers end)
    |> Map.new()
  end

  defp send_error(conn, status, code, message) do
    response =
      ResponseHelpers.with_request_id(conn, %{
        status: "error",
        code: code,
        message: message
      })

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(response))
    |> halt()
  end
end
