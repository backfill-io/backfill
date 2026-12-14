# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.ProjectionSupport do
  @moduledoc false

  alias Backfill.Contracts.Projection
  alias Backfill.Contracts.Types

  @doc "Require the selected inputs for a list row, including fields whose value is nil."
  def require_attributes!(document, attributes) do
    Enum.each(attributes, fn field ->
      case Map.fetch(document, field) do
        :error ->
          raise ArgumentError, "missing projection attribute #{inspect(field)}"

        {:ok, %Ash.NotLoaded{}} ->
          raise ArgumentError, "unloaded projection attribute #{inspect(field)}"

        {:ok, _value} ->
          :ok
      end
    end)

    document
  end

  defmacro define_metadata(opts) do
    projection_module = Keyword.fetch!(opts, :projection_module)
    list_fields = Keyword.fetch!(opts, :list_fields)

    base_columns =
      case Keyword.fetch(opts, :base_columns) do
        {:ok, columns} -> columns
        :error -> Macro.escape([])
      end

    base_properties =
      case Keyword.fetch(opts, :base_properties) do
        {:ok, properties} -> properties
        :error -> Macro.escape(%{})
      end

    status_filter_values = Keyword.get(opts, :status_filter_values)
    include_id_base_row = Keyword.get(opts, :include_id_base_row, false)

    status_filter_ast =
      if is_nil(status_filter_values) do
        []
      else
        [
          quote do
            def status_filter_options do
              Backfill.Contracts.ProjectionSupport.status_filter_options(
                unquote(status_filter_values)
              )
            end
          end
        ]
      end

    serialize_row_ast =
      if include_id_base_row do
        quote do
          def serialize_row(projection_input) when is_map(projection_input) do
            Backfill.Contracts.ProjectionSupport.serialize_row(
              list_projection(),
              unquote(list_fields),
              projection_input,
              base_row: %{
                "id" => Backfill.Contracts.ProjectionSupport.map_get(projection_input, "id")
              }
            )
          end
        end
      else
        quote do
          def serialize_row(projection_input) when is_map(projection_input) do
            Backfill.Contracts.ProjectionSupport.serialize_row(
              list_projection(),
              unquote(list_fields),
              projection_input
            )
          end
        end
      end

    quote do
      def list_projection, do: unquote(projection_module).list_view()

      def list_columns do
        Backfill.Contracts.ProjectionSupport.list_columns(
          list_projection(),
          unquote(list_fields),
          base_columns: unquote(base_columns)
        )
      end

      def default_visible_columns do
        Backfill.Contracts.ProjectionSupport.default_visible_columns(list_columns())
      end

      unquote_splicing(status_filter_ast)

      def dataset_json_schema do
        Backfill.Contracts.ProjectionSupport.dataset_json_schema(
          list_projection(),
          unquote(list_fields),
          base_properties: unquote(base_properties)
        )
      end

      def csv_headers, do: Backfill.Contracts.ProjectionSupport.csv_headers(list_columns())

      unquote(serialize_row_ast)
    end
  end

  def object_projection(name, source, include, opts \\ []) do
    opts
    |> Keyword.merge(name: name, kind: :object, source: source, include: include)
    |> Projection.new!()
  end

  def row_projection(name, source, flatten, include, opts \\ []) do
    opts
    |> Keyword.merge(name: name, kind: :rows, source: source, flatten: flatten, include: include)
    |> Projection.new!()
  end

  def list_columns(projection, fields, opts \\ []) do
    Keyword.get(opts, :base_columns, []) ++ Enum.map(fields, &list_column(projection, &1))
  end

  def default_visible_columns(columns) when is_list(columns) do
    columns
    |> Enum.filter(& &1.default_visible)
    |> Enum.map(& &1.id)
  end

  def dataset_json_schema(projection, fields, opts \\ []) do
    {properties, required} =
      Enum.reduce(
        fields,
        {Keyword.get(opts, :base_properties, %{}), Keyword.get(opts, :base_required, [])},
        fn config, {properties, required} ->
          key = column_id(projection, config)
          schema = field_json_schema(projection, config)

          required =
            if required_field?(projection, config) and key not in required do
              required ++ [key]
            else
              required
            end

          {Map.put(properties, key, schema), required}
        end
      )

    %{
      "type" => "array",
      "items" => maybe_put_required(%{"type" => "object", "properties" => properties}, required)
    }
  end

  def csv_headers(columns) when is_list(columns) do
    Enum.map(columns, & &1.id)
  end

  def create_input_json_schema(projection, opts \\ []) do
    projection
    |> Projection.json_schema!()
    |> drop_required_fields(Keyword.get(opts, :drop_required, []))
  end

  def update_input_json_schema(projection) do
    projection
    |> Projection.json_schema!()
    |> clear_required_fields()
  end

  def drop_required_fields(schema, fields) when is_map(schema) and is_list(fields) do
    case Map.fetch(schema, "required") do
      {:ok, required} ->
        Map.put(schema, "required", Enum.reject(List.wrap(required), &(&1 in fields)))

      :error ->
        schema
    end
  end

  def drop_required_fields(schema, field) when is_binary(field) do
    drop_required_fields(schema, [field])
  end

  def clear_required_fields(schema) when is_map(schema) do
    Map.put(schema, "required", [])
  end

  def serialize_row(projection, fields, projection_input, opts \\ [])
      when is_map(projection_input) do
    projected = Projection.project_flat!(projection, projection_input)

    Enum.reduce(fields, Keyword.get(opts, :base_row, %{}), fn config, row ->
      Map.put(
        row,
        column_id(projection, config),
        serialize_field_value(projection, projected, projection_input, config)
      )
    end)
  end

  def map_get(map, key) when is_map(map) and is_atom(key) do
    cond do
      Map.has_key?(map, key) -> Map.get(map, key)
      Map.has_key?(map, Atom.to_string(key)) -> Map.get(map, Atom.to_string(key))
      true -> nil
    end
  end

  def map_get(map, key) when is_map(map) and is_binary(key) do
    cond do
      Map.has_key?(map, key) ->
        Map.get(map, key)

      match?({:ok, _atom_key}, existing_atom_key(key)) ->
        {:ok, atom_key} = existing_atom_key(key)
        Map.get(map, atom_key)

      true ->
        nil
    end
  end

  def stringify_status(nil), do: nil
  def stringify_status(status) when is_atom(status), do: Atom.to_string(status)
  def stringify_status(status), do: status

  def stringify_id(nil), do: nil
  def stringify_id(%Ash.NotLoaded{}), do: nil
  def stringify_id(value) when is_binary(value), do: value
  def stringify_id(value), do: to_string(value)

  def humanize(nil), do: nil

  def humanize(str) when is_binary(str) do
    str
    |> String.replace("_", " ")
    |> String.split(" ")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  def status_filter_options(values) when is_list(values) do
    Enum.map(values, fn value ->
      {humanize(value), value}
    end)
  end

  defp list_column(projection, config) do
    %{
      id: column_id(projection, config),
      label: config[:label] || projection_field(projection, config).label,
      sortable: Map.get(config, :sortable, false),
      default_visible: Map.get(config, :default_visible, false)
    }
    |> maybe_put(:width, config[:width])
    |> maybe_put(:align, config[:align])
  end

  defp serialize_field_value(projection, projected, projection_input, config) do
    column_key = column_id(projection, config)
    explicit = map_get(projection_input, column_key)

    value =
      case {explicit, projection_path(config)} do
        {value, _path} when not is_nil(value) ->
          value

        {nil, nil} ->
          nil

        {nil, path} ->
          Map.get(projected, Projection.flat_key(projection, path))
      end

    Types.serialize(value)
  end

  defp required_field?(projection, config) do
    case Map.fetch(config, :required) do
      {:ok, required} ->
        required

      :error ->
        case source_path(config) do
          nil -> false
          _path -> projection_field(projection, config).required
        end
    end
  end

  defp field_json_schema(projection, config) do
    schema =
      case config[:schema] do
        %{} = schema ->
          schema

        nil ->
          Projection.field_json_schema!(projection, source_path(config))
      end

    case config[:enum] do
      values when is_list(values) -> Map.put(schema, "enum", values)
      _ -> schema
    end
  end

  defp projection_field(projection, config) do
    Projection.field(projection, source_path(config))
  end

  defp column_id(projection, config) do
    config[:id] || Projection.flat_key(projection, projection_path(config))
  end

  defp source_path(config) do
    config[:source_path] || projection_path(config)
  end

  defp projection_path(config) do
    Map.get(config, :projection_path, config[:path])
  end

  defp existing_atom_key(key) do
    try do
      {:ok, String.to_existing_atom(key)}
    rescue
      ArgumentError -> :error
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_required(schema, []), do: schema
  defp maybe_put_required(schema, required), do: Map.put(schema, "required", required)
end
