# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.DepositProjectionData do
  @moduledoc """
  Builds canonical-style projection input maps from persisted deposit resources.

  Deposits persist their summary fields on the Ash resource while richer fields
  such as line items and cash-back details live on the latest canonical payload.
  This adapter merges both sources for API, dataset, and list consumers.
  """

  alias Backfill.Contracts.Surface.DepositProjectionMetadata
  alias Backfill.Contracts.ProjectionSupport

  @list_attributes ~w(
    id source_id source_system document_number deposit_date
    deposit_to_account_id line_count total_amount currency status
  )a

  @doc "Deposit attributes for list rows. The latest version can supply line items."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    current = current_deposit_fields(document)
    line_items = effective_line_items(payload, current)
    line_count = line_count(line_items, current)

    %{
      "id" => current["id"] || payload["id"],
      "source_id" => payload["source_id"] || current["source_id"],
      "source_system" => current["source_system"] || payload["source_system"],
      "connection_id" => current["connection_id"] || payload["connection_id"],
      "document_number" => current["document_number"] || payload["document_number"],
      "status" => current["status"] || payload["status"],
      "currency" => current["currency"] || payload["currency"],
      "total_amount" => current["total_amount"] || payload["total_amount"],
      "deposit_date" => current["deposit_date"] || payload["deposit_date"],
      "memo" => current["memo"] || payload["memo"],
      "deposit_to_account_id" =>
        current["deposit_to_account_id"] || payload["deposit_to_account_id"],
      "deposit_to_account_code" =>
        payload["deposit_to_account_code"] || current["deposit_to_account_code"],
      "cashback_amount" => current["cashback_amount"] || payload["cashback_amount"],
      "cashback_account_id" => payload["cashback_account_id"] || current["cashback_account_id"],
      "cashback_memo" => payload["cashback_memo"] || current["cashback_memo"],
      "lines" => line_items,
      "dimensions" => payload["dimensions"] || current["dimensions"] || %{},
      "metadata" => current["metadata"] || payload["metadata"] || %{},
      "line_count" => line_count
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(opts)
    |> DepositProjectionMetadata.serialize_row()
  end

  defp current_deposit_fields(document) do
    %{
      "id" => Map.get(document, :id),
      "source_id" => Map.get(document, :source_id),
      "source_system" => Map.get(document, :source_system),
      "connection_id" => Map.get(document, :connection_id),
      "document_number" => Map.get(document, :document_number),
      "status" => ProjectionSupport.stringify_status(Map.get(document, :status)),
      "currency" => Map.get(document, :currency),
      "total_amount" => Map.get(document, :total_amount),
      "deposit_date" => Map.get(document, :deposit_date),
      "memo" => Map.get(document, :memo),
      "deposit_to_account_id" => Map.get(document, :deposit_to_account_id),
      "deposit_to_account_code" => nil,
      "cashback_amount" => Map.get(document, :cashback_amount),
      "cashback_account_id" => nil,
      "cashback_memo" => nil,
      "dimensions" => %{},
      "metadata" => Map.get(document, :metadata) || %{},
      "line_count" => Map.get(document, :line_count) || 0
    }
  end

  defp effective_line_items(payload, _current) do
    case payload["lines"] || payload["line_items"] do
      line_items when is_list(line_items) ->
        Enum.map(line_items, &normalize_line_item/1)

      _ ->
        []
    end
  end

  defp line_count([], current), do: current["line_count"] || 0
  defp line_count(line_items, _current), do: length(line_items)

  defp normalize_line_item(%{} = line_item) do
    dimensions = map_value(line_item, "dimensions") || %{}

    %{
      "line_number" => normalize_line_number(map_value(line_item, "line_number")),
      "line_key" => map_value(line_item, "line_key") || Map.get(dimensions, "line_key"),
      "line_ref" => map_value(line_item, "line_ref"),
      "source_document_type" => map_value(line_item, "source_document_type"),
      "source_document_id" => map_value(line_item, "source_document_id"),
      "source_document_number" => map_value(line_item, "source_document_number"),
      "amount" => map_value(line_item, "amount"),
      "currency" => map_value(line_item, "currency"),
      "account_id" => map_value(line_item, "account_id"),
      "account_code" => map_value(line_item, "account_code"),
      "customer_id" => map_value(line_item, "customer_id"),
      "description" => map_value(line_item, "description"),
      "payment_method" => map_value(line_item, "payment_method"),
      "check_number" => map_value(line_item, "check_number"),
      "reference_number" => map_value(line_item, "reference_number"),
      "dimensions" => dimensions,
      "metadata" => map_value(line_item, "metadata") || %{}
    }
  end

  defp normalize_line_item(_), do: %{}

  defp map_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(map, key)
  end

  defp normalize_line_number(nil), do: nil

  defp normalize_line_number(value) when is_binary(value) do
    case Integer.parse(value) do
      {line_number, ""} -> line_number
      _ -> value
    end
  end

  defp normalize_line_number(value), do: value
end
