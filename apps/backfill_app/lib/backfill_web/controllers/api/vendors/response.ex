# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Vendors.Response do
  @moduledoc false

  alias Backfill.Permissions
  alias BackfillWeb.Api.ResponseHelpers

  @identifier_keys ~w(tax_id tax_ids tax_id_number tax_id_last4 tin ssn ein itin)

  # The v1 response requires a nullable tax_ids field. An empty list would
  # clear the stored IDs if a sync client sent the record back.
  def public_vendor(vendor, actor) do
    %{
      vendor
      | tax_ids: nil,
        tax_id_number: nil,
        metadata: public_metadata(vendor.metadata, actor)
    }
  end

  defp public_metadata(metadata, actor) do
    if Permissions.has_permission?(actor, "finance:read"), do: without_tax_ids(metadata)
  end

  defp without_tax_ids(map) when is_map(map) do
    for {key, value} <- map, String.downcase(to_string(key)) not in @identifier_keys, into: %{} do
      {key, without_tax_ids(value)}
    end
  end

  defp without_tax_ids(list) when is_list(list), do: Enum.map(list, &without_tax_ids/1)
  defp without_tax_ids(value), do: value

  # Parser and persistence errors can contain the rejected input.
  def field_errors(errors) do
    Map.new(errors, fn {field, messages} ->
      case to_string(field) do
        "tax_ids" ->
          {field, ["Expected an array of tax ID objects"]}

        "metadata" ->
          {field, ["Expected a metadata object"]}

        key when key in ["base", "canonical"] or key in @identifier_keys ->
          {field, ["Invalid vendor data"]}

        _ ->
          {field, messages}
      end
    end)
  end

  # Cached POSTs bypass the controller. Apply today's disclosure rules to
  # the v1 wire format, where metadata is itself a JSON string.
  def replay(body, actor) do
    case Jason.decode(body) do
      {:ok, %{"data" => data} = response} when is_map(data) ->
        safe =
          data
          |> Map.drop(@identifier_keys)
          |> Map.put("tax_ids", nil)
          |> Map.replace_lazy("metadata", &replay_metadata(&1, actor))

        if safe == data, do: body, else: Jason.encode!(%{response | "data" => safe})

      {:ok, %{"details" => details} = response} when is_map(details) ->
        errors = field_errors(details)

        if errors == details do
          body
        else
          response
          |> Map.put("details", errors)
          |> Map.put("errors", ResponseHelpers.format_field_errors(errors))
          |> Jason.encode!()
        end

      {:ok, %{}} ->
        body

      _ ->
        "{}"
    end
  end

  defp replay_metadata(encoded, actor) when is_binary(encoded) do
    with {:ok, metadata} when is_map(metadata) <- Jason.decode(encoded),
         safe when is_map(safe) <- public_metadata(metadata, actor) do
      if safe == metadata, do: encoded, else: Jason.encode!(safe)
    else
      _ -> nil
    end
  end

  defp replay_metadata(_, _), do: nil
end
