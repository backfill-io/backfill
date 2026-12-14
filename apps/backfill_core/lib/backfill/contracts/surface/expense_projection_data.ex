# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.ExpenseProjectionData do
  @moduledoc """
  Builds canonical-style projection input maps from persisted expense resources.

  Expenses keep some fields on the Ash resource and some only in the latest
  canonical payload, so this adapter merges both sources for API, dataset,
  and export consumers.
  """

  alias Backfill.Canonical.PaymentMethodType
  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.ExpenseProjectionMetadata
  alias Backfill.Contracts.Surface.RollupResolver

  @list_attributes ~w(
    id source_system expense_date document_date inserted_at
    vendor_name description category amount currency approval_status
    payment_method payment_method_type
  )a

  @doc "Expense attributes for list rows. The query loads the payment account and version separately."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    current = current_expense_fields(document)
    lines = Keyword.get(opts, :lines, current_lines(document))
    rollups = RollupResolver.resolve(document, lines, payload)

    document_date =
      current["document_date"] || payload["document_date"] || current["expense_date"] ||
        payload["expense_date"]

    effective_date = current["effective_date"] || payload["effective_date"] || document_date

    %{
      "id" => current["id"] || payload["id"],
      "source_id" => current["source_id"] || payload["source_id"],
      "source_system" => current["source_system"] || payload["source_system"],
      "connection_id" => current["connection_id"] || payload["connection_id"],
      "amount" => current["amount"] || payload["amount"],
      "total_amount" =>
        Map.get(document, :total_amount) || payload["total_amount"] || current["amount"] ||
          payload["amount"],
      "subtotal" => rollups.subtotal,
      "discount_amount" =>
        Map.get(document, :discount_amount) || payload["discount_amount"] ||
          rollups.discount_amount,
      "currency" => current["currency"] || payload["currency"],
      "tax_amount" => current["tax_amount"] || payload["tax_amount"],
      "document_date" => document_date,
      "effective_date" => effective_date,
      "expense_date" => current["expense_date"] || payload["expense_date"] || document_date,
      "status" => current["status"] || payload["status"],
      "category" => current["category"] || payload["category"],
      "description" => current["description"] || payload["description"],
      "expense_account_id" => current["expense_account_id"] || payload["expense_account_id"],
      "expense_account_code" =>
        payload["expense_account_code"] || current["expense_account_code"],
      "vendor_id" => current["vendor_id"] || payload["vendor_id"],
      "vendor_name" => current["vendor_name"] || payload["vendor_name"],
      "is_1099_eligible" =>
        if is_nil(current["is_1099_eligible"]) and Map.has_key?(payload, "is_1099_eligible") do
          payload["is_1099_eligible"]
        else
          current["is_1099_eligible"]
        end,
      "form_1099_type" => current["form_1099_type"] || payload["form_1099_type"],
      "payment_method" => current["payment_method"] || payload["payment_method"],
      "payment_method_type" =>
        current["payment_method_type"] || payload["payment_method_type"] ||
          PaymentMethodType.normalize(current["payment_method"] || payload["payment_method"]),
      "payment_method_details" =>
        payload["payment_method_details"] || current["payment_method_details"] || %{},
      "payment_account_id" => current["payment_account_id"] || payload["payment_account_id"],
      "lines" => merged_line_items(document, payload, current),
      "dimensions" => payload["dimensions"] || current["dimensions"] || %{},
      "metadata" => current["metadata"] || payload["metadata"] || %{},
      "merchant" => current["vendor_name"] || payload["vendor_name"],
      "payment_account" => payment_account_display(document, payload),
      "approval_status" => current["approval_status"],
      "inserted_at" => Map.get(document, :inserted_at)
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(opts)
    |> ExpenseProjectionMetadata.serialize_row()
  end

  defp merged_line_items(document, payload, current) do
    case payload["lines"] || payload["line_items"] do
      lines when is_list(lines) -> Enum.map(lines, &normalize_payload_line/1)
      _ -> current["lines"] || current_lines(document)
    end
  end

  defp current_expense_fields(document) do
    %{
      "id" => Map.get(document, :id),
      "source_id" => Map.get(document, :source_id),
      "source_system" => Map.get(document, :source_system),
      "connection_id" => Map.get(document, :connection_id),
      "amount" => Map.get(document, :amount),
      "currency" => Map.get(document, :currency),
      "tax_amount" => Map.get(document, :tax_amount),
      "document_date" => Map.get(document, :document_date),
      "effective_date" => Map.get(document, :effective_date),
      "expense_date" => Map.get(document, :expense_date),
      "status" => current_status(document),
      "category" => Map.get(document, :category),
      "description" => Map.get(document, :description),
      "expense_account_id" =>
        document |> Map.get(:expense_account_id) |> ProjectionSupport.stringify_id(),
      "expense_account_code" => Map.get(document, :expense_account_code),
      "vendor_id" => Map.get(document, :vendor_id),
      "vendor_name" => Map.get(document, :vendor_name),
      "is_1099_eligible" => Map.get(document, :is_1099_eligible),
      "form_1099_type" => Map.get(document, :form_1099_type),
      "payment_method" => Map.get(document, :payment_method),
      "payment_method_type" => Map.get(document, :payment_method_type),
      "payment_method_details" => Map.get(document, :payment_method_details) || %{},
      "payment_account_id" =>
        document |> Map.get(:payment_account_id) |> ProjectionSupport.stringify_id(),
      "lines" => current_lines(document),
      "dimensions" => %{},
      "metadata" => Map.get(document, :metadata) || %{},
      "approval_status" => ProjectionSupport.stringify_status(Map.get(document, :approval_status))
    }
  end

  defp current_lines(document) do
    case Map.get(document, :document_lines, []) do
      %Ash.NotLoaded{} -> []
      nil -> []
      lines -> Enum.map(List.wrap(lines), &build_line/1)
    end
  end

  defp build_line(%{} = line) do
    dimensions = Map.get(line, :dimensions, %{}) || %{}

    %{
      "line_number" => normalize_line_number(Map.get(line, :line_number)),
      "line_key" => Map.get(line, :line_key) || Map.get(dimensions, "line_key"),
      "line_type" => normalize_line_type(Map.get(line, :line_type)),
      "description" => Map.get(line, :description),
      "amount" => Map.get(line, :amount),
      "quantity" => Map.get(line, :quantity),
      "expense_account_id" => Map.get(dimensions, "expense_account_id"),
      "expense_account_code" => Map.get(dimensions, "expense_account_code"),
      "dimensions" => dimensions,
      "metadata" => Map.get(dimensions, "metadata") || %{}
    }
  end

  defp build_line(_), do: %{}

  defp normalize_payload_line(%{} = line) do
    dimensions = map_value(line, "dimensions") || %{}

    %{
      "line_number" => normalize_line_number(map_value(line, "line_number")),
      "line_key" => map_value(line, "line_key") || Map.get(dimensions, "line_key"),
      "line_type" => normalize_line_type(map_value(line, "line_type")),
      "description" => map_value(line, "description"),
      "amount" => map_value(line, "amount"),
      "quantity" => map_value(line, "quantity"),
      "expense_account_id" => map_value(line, "expense_account_id"),
      "expense_account_code" => map_value(line, "expense_account_code"),
      "dimensions" => dimensions,
      "metadata" => map_value(line, "metadata") || %{}
    }
  end

  defp normalize_payload_line(_), do: %{}

  defp current_status(document) do
    case Map.get(document, :approval_status) do
      nil -> nil
      status -> ProjectionSupport.stringify_status(status)
    end
  end

  defp payment_account_display(document, payload) do
    cond do
      account = Map.get(document, :payment_account) ->
        case account do
          %Ash.NotLoaded{} -> payment_account_fallback(document, payload)
          %{name: name} when is_binary(name) -> name
          _ -> payment_account_fallback(document, payload)
        end

      true ->
        payment_account_fallback(document, payload)
    end
  end

  defp payment_account_fallback(document, payload) do
    Map.get(document, :payment_method) || payload["payment_method"]
  end

  defp map_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(map, key)
  end

  defp normalize_line_type(nil), do: nil
  defp normalize_line_type(type) when is_atom(type), do: Atom.to_string(type)
  defp normalize_line_type(type), do: type

  defp normalize_line_number(nil), do: nil

  defp normalize_line_number(value) when is_binary(value) do
    case Integer.parse(value) do
      {line_number, ""} -> line_number
      _ -> value
    end
  end

  defp normalize_line_number(value), do: value
end
