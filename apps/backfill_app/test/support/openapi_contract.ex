# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.OpenAPIContract do
  @moduledoc """
  Test endpoint for API controller tests. Validate after the real endpoint has
  returned so a contract failure fails the caller, including in async tests.
  """
  @behaviour Plug

  import ExUnit.Assertions

  alias BackfillWeb.Endpoint
  alias BackfillWeb.Router
  alias ExJsonSchema.Validator

  # Resolve local refs once. The validation keywords used by these OpenAPI 3.1
  # schemas are shared with the draft supported by ExJsonSchema.
  @root Backfill.OpenAPI.spec_json() |> Jason.decode!() |> ExJsonSchema.Schema.resolve()

  @impl Plug
  defdelegate init(opts), to: Endpoint

  defdelegate path(path), to: Endpoint
  defdelegate url(), to: Endpoint
  defdelegate static_path(path), to: Endpoint

  @impl Plug
  def call(conn, opts) do
    conn = Endpoint.call(conn, opts)
    if String.starts_with?(conn.request_path, "/v1/"), do: check_contract(conn)
    conn
  end

  defp check_contract(conn) do
    %{route: route} = Phoenix.Router.route_info(Router, conn.method, conn.request_path, conn.host)
    path = Regex.replace(~r/:([a-z_]+)/, route, "{\\1}")
    operation = @root.schema["paths"][path][String.downcase(conn.method)]
    status = to_string(conn.status)
    [content_type] = Plug.Conn.get_resp_header(conn, "content-type")
    media_type = content_type |> String.split(";") |> hd()

    body =
      if media_type == "application/json", do: Jason.decode!(IO.iodata_to_binary(conn.resp_body))

    label = "#{conn.method} #{path} #{status} #{media_type}"

    unless replay_fixture?(conn, route, body) do
      schema = operation["responses"][status]["content"][media_type]["schema"]
      assert schema, "Undocumented response: #{label}"
      if media_type == "application/json", do: assert_valid(schema, body, label)

      if conn.status in 200..299 do
        assert_request(conn, operation, body)
      end
    end
  end

  # IdempotencyAuthorizationTest seeds this exact marker instead of a resource.
  # Real replays, including webhook creation, must still match the schema.
  defp replay_fixture?(conn, route, body) do
    body == %{"cached_route" => route} and
      Plug.Conn.get_resp_header(conn, "idempotency-replayed") == ["true"]
  end

  defp assert_request(conn, operation, body) do
    for %{"required" => true, "name" => name, "in" => location, "schema" => schema} <-
          operation["parameters"] || [],
        location in ["header", "query"] do
      value =
        case location do
          "header" ->
            assert [value] = Plug.Conn.get_req_header(conn, String.downcase(name))
            value

          "query" ->
            Map.fetch!(conn.params, name)
        end

      assert_valid(schema, value, "#{operation["operationId"]} #{name}")
    end

    schema = operation["requestBody"]["content"]["application/json"]["schema"]

    # A successful bulk HTTP response can contain deliberately invalid items.
    if schema && !partial_failure?(body) do
      assert_valid(schema, conn.body_params, "#{operation["operationId"]} request")
    end
  end

  defp partial_failure?(%{"object" => name, "data" => %{"failed" => n}})
       when name in ["bulk_result", "batch_result"] and n > 0, do: true

  defp partial_failure?(_body), do: false

  defp assert_valid(schema, data, label) do
    case Validator.validate_fragment(@root, schema, data) do
      :ok -> :ok
      {:error, errors} -> flunk("#{label} violates OpenAPI: #{inspect(errors)}")
    end
  end
end
