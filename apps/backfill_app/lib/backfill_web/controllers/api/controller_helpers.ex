# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.ControllerHelpers do
  @moduledoc """
  Shared helpers for REST API controllers.

  Provides pagination, parsing, serialization, and ingest parameter
  building. All contract-based controllers delegate to these functions
  instead of defining their own private helpers.
  """

  alias Ash.Query
  alias Backfill.Contracts.Types
  alias Backfill.JsonEncoders
  alias Backfill.Platform.ConnectionDefaults

  require Ash.Query

  @max_idempotency_key_bytes 255
  @duplicate_idempotency_key_message "Only one Idempotency-Key header is allowed."

  # ── Command identity ───────────────────────────────────────────────

  @doc """
  Validates an optional Idempotency-Key header for API replay middleware.
  """
  def optional_idempotency_key([]), do: {:ok, nil}
  def optional_idempotency_key([key]), do: validate_idempotency_key(key)

  def optional_idempotency_key(_headers),
    do: {:error, @duplicate_idempotency_key_message}

  @doc """
  Binds provenance command identity to one accepted Idempotency-Key, falling
  back to the request ID when the header is absent.
  """
  def command_idempotency_key(request_id, []) when is_binary(request_id),
    do: {:ok, "request:#{request_id}"}

  def command_idempotency_key(_request_id, [key]) do
    with {:ok, key} <- validate_idempotency_key(key) do
      {:ok, "idempotency:#{key}"}
    end
  end

  def command_idempotency_key(_request_id, _headers),
    do: {:error, @duplicate_idempotency_key_message}

  # ── Pagination ──────────────────────────────────────────────────────

  @doc """
  Parses limit/page/offset from query params.

  Defaults: limit 50 (max 200), page 1.
  """
  def pagination_params(params) do
    limit = parse_limit(params["limit"], 50, 200)
    page = parse_int(params["page"], 1)
    offset = (page - 1) * limit
    %{limit: limit, page: page, offset: offset}
  end

  @doc """
  Reads one offset page and returns `{records, pagination}` with total metadata.

  The count query reuses the same filters as the read query, but strips
  limit/offset/load so pagination metadata describes the whole filtered result.
  """
  def read_page!(query, %{limit: limit, page: page, offset: offset}, opts) do
    count_opts = Keyword.drop(opts, [:load])

    total_count =
      query
      |> Query.unset([:limit, :offset, :load, :sort])
      |> Ash.count!(count_opts)

    records = Ash.read!(query, opts)

    {records,
     %{
       page: page,
       limit: limit,
       total_count: total_count,
       has_more: offset + length(records) < total_count
     }}
  end

  @doc """
  Builds pagination metadata for in-memory list pagination.
  """
  def pagination(%{limit: limit, page: page, offset: offset}, total_count, returned_count) do
    %{
      page: page,
      limit: limit,
      total_count: total_count,
      has_more: offset + returned_count < total_count
    }
  end

  @doc """
  Parses a public sort parameter into an Ash sort spec.

  `sort=field` sorts ascending. `sort=-field` sorts descending. Multiple fields
  may be comma-separated. `allowed_fields` maps public field names to Ash fields.
  """
  def sort_param(params, allowed_fields, default) do
    parse_sort(params["sort"], allowed_fields, default)
  end

  def parse_sort(nil, _allowed_fields, default), do: {:ok, default}
  def parse_sort("", _allowed_fields, default), do: {:ok, default}

  def parse_sort(value, allowed_fields, _default) when is_binary(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, acc} ->
      {field, direction} = sort_field(raw)

      case Map.fetch(allowed_fields, field) do
        {:ok, ash_field} ->
          {:cont, {:ok, acc ++ [{ash_field, direction}]}}

        :error ->
          allowed = allowed_fields |> Map.keys() |> Enum.sort() |> Enum.join(", ")
          {:halt, {:error, {:invalid_payload, %{"sort" => "must be one of #{allowed}"}}}}
      end
    end)
  end

  def parse_sort(_value, allowed_fields, _default) do
    allowed = allowed_fields |> Map.keys() |> Enum.sort() |> Enum.join(", ")
    {:error, {:invalid_payload, %{"sort" => "must be one of #{allowed}"}}}
  end

  def apply_sort(query, nil), do: query
  def apply_sort(query, []), do: query

  def apply_sort(query, sort) do
    query
    |> Query.unset(:sort)
    |> Query.sort(sort)
  end

  def sort_items(items, nil), do: items
  def sort_items(items, []), do: items

  def sort_items(items, sort) when is_list(items) do
    sort
    |> Enum.reverse()
    |> Enum.reduce(items, fn {field, direction}, sorted ->
      Enum.sort_by(sorted, &sortable_value(&1, field), sort_direction(direction))
    end)
  end

  def parse_limit(nil, default, _max), do: default

  def parse_limit(val, default, max) when is_binary(val) do
    case Integer.parse(val) do
      {int, ""} -> min(max(int, 1), max)
      _ -> default
    end
  end

  def parse_limit(val, _default, max) when is_integer(val), do: min(max(val, 1), max)

  def parse_int(nil, default), do: default

  def parse_int(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {int, ""} -> int
      _ -> default
    end
  end

  def parse_int(val, _default) when is_integer(val), do: val

  defp sort_field("-" <> field), do: {field, :desc}
  defp sort_field(field), do: {field, :asc}

  defp sortable_value(%{} = item, field) when is_atom(field) do
    Map.get(item, field) || Map.get(item, Atom.to_string(field)) || ""
  end

  defp sortable_value(%{} = item, field) when is_binary(field) do
    Map.get(item, field) || ""
  end

  defp sort_direction(:desc), do: :desc
  defp sort_direction(_direction), do: :asc

  defp validate_idempotency_key(key) when is_binary(key) do
    key = String.trim(key)

    cond do
      key == "" ->
        {:error, "Idempotency-Key must not be blank."}

      byte_size(key) > @max_idempotency_key_bytes ->
        {:error, "Idempotency-Key must be 255 bytes or fewer."}

      not Enum.all?(:binary.bin_to_list(key), &(&1 in 0x21..0x7E)) ->
        {:error, "Idempotency-Key contains invalid characters."}

      true ->
        {:ok, key}
    end
  end

  defp validate_idempotency_key(_key),
    do: {:error, "Idempotency-Key contains invalid characters."}

  # ── Date parsing ────────────────────────────────────────────────────

  @doc "Parses an ISO 8601 date string, returning the Date or nil."
  def parse_date(nil), do: nil

  def parse_date(date_str) when is_binary(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  @doc "Parses a required date, returning `{:ok, date}` or an error tuple."
  def parse_required_date(nil), do: {:error, {:invalid_payload, %{"document_date" => "required"}}}

  def parse_required_date(date_str) when is_binary(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} -> {:ok, date}
      {:error, _} -> {:error, {:invalid_payload, %{"document_date" => "invalid date format"}}}
    end
  end

  # ── Decimal parsing ─────────────────────────────────────────────────

  @doc "Parses a required decimal value with field-level errors."
  def parse_required_decimal(nil, field),
    do: {:error, {:invalid_payload, %{field => "required"}}}

  def parse_required_decimal("", field),
    do: {:error, {:invalid_payload, %{field => "required"}}}

  def parse_required_decimal(val, field) when is_binary(val) do
    case Decimal.parse(val) do
      {decimal, ""} -> {:ok, decimal}
      _ -> {:error, {:invalid_payload, %{field => "invalid decimal format"}}}
    end
  end

  def parse_required_decimal(val, _field) when is_number(val), do: {:ok, Decimal.from_float(val)}
  def parse_required_decimal(%Decimal{} = val, _field), do: {:ok, val}

  # ── DateTime formatting ─────────────────────────────────────────────

  def format_datetime(nil), do: nil
  def format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  def format_datetime(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)

  # ── Error formatting ────────────────────────────────────────────────

  def format_ash_error(%Ash.Error.Invalid{} = error) do
    error.errors
    |> Enum.map(fn e -> {e.field || :base, Exception.message(e)} end)
    |> Map.new()
  end

  def format_ash_error(error), do: %{base: inspect(error)}

  @doc """
  Converts lifecycle action failures into API error tuples.

  Resource lifecycle actions report invalid-state transitions on
  `:approval_status`; those are conflicts. Other Ash validation errors remain
  validation failures.
  """
  def lifecycle_error(%Ash.Error.Invalid{} = error) do
    lifecycle_message =
      Enum.find_value(error.errors, fn
        %{field: :approval_status} = error ->
          message = Exception.message(error)

          if lifecycle_state_error?(message) do
            message
          end

        _ ->
          nil
      end)

    case lifecycle_message do
      nil -> {:error, {:invalid_payload, format_ash_error(error)}}
      message -> {:error, {:conflict, message}}
    end
  end

  def lifecycle_error(error), do: {:error, {:server_error, inspect(error)}}

  @doc """
  Runs a lifecycle workflow action for an API resource and re-renders the updated record.
  """
  def lifecycle_action(conn, resource_module, id, action_fun, render_fun, resource_label)
      when is_atom(resource_module) and is_function(action_fun, 2) and is_function(render_fun, 5) do
    tenant_id = conn.assigns.current_tenant.id
    actor = conn.assigns.actor
    opts = [actor: actor, tenant: tenant_id]

    case resource_module
         |> Ash.Query.filter(id == ^id)
         |> Ash.read_one(actor: actor, tenant: tenant_id) do
      {:ok, nil} ->
        {:error, {:not_found, "#{resource_label} not found"}}

      {:ok, record} ->
        case action_fun.(record, opts) do
          {:ok, updated} -> render_fun.(conn, :ok, tenant_id, actor, updated.id)
          {:error, error} -> lifecycle_error(error)
        end

      {:error, _} ->
        {:error, {:server_error, "Failed to fetch #{String.downcase(resource_label)}"}}
    end
  end

  defp lifecycle_state_error?(message) do
    String.contains?(message, "can only") or
      String.contains?(message, "cannot void") or
      String.contains?(message, "already voided")
  end

  # ── Workflow payload helpers ────────────────────────────────────────

  @doc "An explicit empty list clears the field. An omitted list leaves it unchanged."
  def put_list_param(attrs, _key, value) when value in [nil, ""], do: attrs
  def put_list_param(attrs, key, value), do: Map.put(attrs, key, value)

  @doc """
  Merges an atom-keyed Ash-style update map into a canonical workflow payload.
  """
  def merge_string_attrs(payload, attrs) when is_map(payload) and is_map(attrs) do
    attrs
    |> Map.new(fn {key, value} -> {to_string(key), payload_value(value)} end)
    |> then(&Map.merge(payload, &1))
  end

  @doc """
  Adds the source identity needed for canonical workflow upserts.
  """
  def put_payload_identity(payload, record, document_id_key) do
    payload
    |> put_payload_default(document_id_key, record.source_id)
    |> put_payload_default("source_id", record.source_id)
    |> put_payload_default("source_system", record.source_system || "api")
    |> put_payload_default("connection_id", Map.get(record, :connection_id))
    |> put_payload_default("subsidiary_id", Map.get(record, :subsidiary_id))
  end

  @doc """
  Puts a canonical workflow payload value only when the field is absent or blank.
  """
  def put_payload_default(payload, _key, value) when value in [nil, ""], do: payload

  def put_payload_default(payload, key, value) when is_map(payload) do
    case Map.get(payload, key) do
      nil -> Map.put(payload, key, payload_value(value))
      "" -> Map.put(payload, key, payload_value(value))
      _ -> payload
    end
  end

  # ── Contract-based serialization ────────────────────────────────────

  @doc """
  Serializes an Ash record using a contract module.

  Iterates non-system fields, calls `Contract.extract/2` and
  `Types.serialize/1`, then appends `:id`, `:created_at`, `:updated_at`.
  """
  def serialize_record(record, contract) do
    data =
      contract.fields()
      |> Enum.reject(& &1.system)
      |> Map.new(fn field ->
        value = contract.extract(record, field.name)
        {Atom.to_string(field.name), Types.serialize(value)}
      end)
      |> Map.put("created_at", format_datetime(record.inserted_at))
      |> Map.put("updated_at", format_datetime(record.updated_at))

    %{
      "id" => record.id,
      "object" => contract.object_name(),
      "data" => data
    }
  end

  @doc """
  Serializes a projection-backed record response with nested maps/lists preserved.

  Projected data is recursively normalized for JSON while retaining object
  structure, then augmented with `created_at` and `updated_at` for parity with
  the existing contract-backed responses.
  """
  def serialize_projected_record(record, object_name, projected_data) do
    data =
      projected_data
      |> serialize_projected_data()
      |> Map.put("created_at", format_datetime(record.inserted_at))
      |> Map.put("updated_at", format_datetime(record.updated_at))

    %{
      "id" => record.id,
      "object" => object_name,
      "data" => data
    }
  end

  @doc """
  Wraps a list of serialized records in Stripe-style list envelope.

  Returns `%{"object" => "list", "data" => [...], "pagination" => %{...}}`.
  """
  def serialize_list(records, contract, pagination) do
    %{
      "object" => "list",
      "data" => Enum.map(records, &serialize_record(&1, contract)),
      "pagination" => pagination
    }
  end

  @doc """
  Wraps projection-backed responses in the standard list envelope.
  """
  def serialize_projected_list(records, object_name, projection_fn, pagination)
      when is_function(projection_fn, 1) do
    %{
      "object" => "list",
      "data" =>
        Enum.map(records, fn record ->
          serialize_projected_record(record, object_name, projection_fn.(record))
        end),
      "pagination" => pagination
    }
  end

  @doc """
  Returns a Stripe-style deleted object response.
  """
  def serialize_deleted(id, contract) do
    %{
      "id" => id,
      "object" => contract.object_name(),
      "deleted" => true
    }
  end

  @doc """
  Returns a deleted object envelope when only the object name is needed.

  Pass `:voided` for posted documents that were reversed rather than destroyed, or
  `:tombstoned` for a semantic delete that preserves immutable canonical history.
  """
  def serialize_deleted_object(id, object_name, action \\ :deleted)

  def serialize_deleted_object(id, object_name, :voided) when is_binary(object_name) do
    %{
      "id" => id,
      "object" => object_name,
      "deleted" => true,
      "voided" => true
    }
  end

  def serialize_deleted_object(id, object_name, :tombstoned) when is_binary(object_name) do
    %{
      "id" => id,
      "object" => object_name,
      "deleted" => true,
      "tombstoned" => true
    }
  end

  def serialize_deleted_object(id, object_name, :deleted) when is_binary(object_name) do
    %{
      "id" => id,
      "object" => object_name,
      "deleted" => true
    }
  end

  @doc """
  Serializes a record with an explicit runtime data map.
  """
  def serialize_runtime_record(record, object_name, data) do
    %{
      "id" => record.id,
      "object" => object_name,
      "data" => JsonEncoders.to_json_safe(data)
    }
  end

  @doc """
  Wraps a list of runtime-serialized records in the standard list envelope.
  """
  def serialize_runtime_list(records, object_name, data_fun, pagination) do
    %{
      "object" => "list",
      "data" =>
        Enum.map(records, fn record ->
          serialize_runtime_record(record, object_name, data_fun.(record))
        end),
      "pagination" => pagination
    }
  end

  # ── Ingest parameter building ───────────────────────────────────────

  @doc """
  Validates params via a contract and builds the `%{tenant_id, canonical}` shape
  expected by canonical ingest domain functions.

  Auto-generates a `source_id` mapped to the contract's identity field name
  if the caller doesn't provide one. Sets `source_system` to `"api"` and stamps
  the tenant's default first-party connection (so replays dedupe on the source
  identity instead of inserting duplicate NULL-connection rows).
  """
  def build_ingest_params(params, contract, tenant_id) do
    # Find the identity field name (e.g., :customer_id, :invoice_id)
    identity_field =
      case contract.identity_fields() do
        [%{name: name} | _] -> Atom.to_string(name)
        _ -> "source_id"
      end

    # Auto-generate the identity value if not provided
    params =
      if Map.get(params, identity_field) in [nil, ""] do
        Map.put(params, identity_field, Ash.UUID.generate())
      else
        params
      end

    params = Map.put(params, "source_system", "api")

    case contract.validate(params) do
      {:ok, validated} ->
        canonical = ConnectionDefaults.put_api_connection_id(validated, tenant_id)
        {:ok, %{tenant_id: tenant_id, canonical: canonical}}

      {:error, errors} ->
        {:error, {:invalid_payload, errors}}
    end
  end

  defp serialize_projected_data(%{__struct__: _} = value), do: Types.serialize(value)

  defp serialize_projected_data(%{} = value) do
    Enum.reduce(value, %{}, fn
      {_key, nil}, acc ->
        acc

      {key, nested_value}, acc ->
        Map.put(acc, to_string(key), serialize_projected_data(nested_value))
    end)
  end

  defp serialize_projected_data(value) when is_list(value) do
    Enum.map(value, &serialize_projected_data/1)
  end

  defp serialize_projected_data(value) when is_integer(value), do: value
  defp serialize_projected_data(true), do: true
  defp serialize_projected_data(false), do: false
  defp serialize_projected_data(value), do: Types.serialize(value)

  defp payload_value(%Decimal{} = value), do: Decimal.to_string(value)
  defp payload_value(value) when is_boolean(value), do: value
  defp payload_value(value) when is_atom(value), do: Atom.to_string(value)
  defp payload_value(value), do: value
end
