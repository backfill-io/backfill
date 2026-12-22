# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.PartyResponse do
  @moduledoc false

  alias Backfill.{Permissions, TaxIdPrivacy}
  alias BackfillWeb.Api.ResponseHelpers

  def public_customer(customer, actor) do
    %{
      customer
      | tax_ids: nil,
        tax_exemption_certificate: nil,
        metadata: public_metadata(customer.metadata, actor)
    }
  end

  defp public_metadata(metadata, actor) do
    if Permissions.has_permission?(actor, "finance:read"),
      do: TaxIdPrivacy.without_identifiers(metadata)
  end

  # Both contract parsing and persistence errors can repeat the rejected input.
  def field_errors(errors) do
    Map.new(errors, fn {field, messages} ->
      case to_string(field) do
        "tax_ids" ->
          {field, ["Expected an array of tax ID objects"]}

        "tax_exemption_certificate" ->
          {field, ["Expected a tax exemption certificate object"]}

        "metadata" ->
          {field, ["Expected a metadata object"]}

        key when key in ["base", "canonical"] ->
          {field, ["Invalid record data"]}

        key ->
          if TaxIdPrivacy.identifier_key?(key),
            do: {field, ["Invalid tax identifier"]},
            else: {field, messages}
      end
    end)
  end

  # A cached POST bypasses the controller. Earlier versions stored the raw
  # record, including a JSON-encoded metadata field, or a rejected input.
  def replay(body, actor) do
    case Jason.decode(body) do
      {:ok, %{"data" => data} = response} when is_map(data) ->
        safe =
          data
          |> Map.reject(fn {key, _} -> TaxIdPrivacy.identifier_key?(key) end)
          |> Map.put("tax_ids", nil)
          |> Map.put("tax_exemption_certificate", nil)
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
