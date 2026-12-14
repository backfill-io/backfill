# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.BillPaymentProjectionData do
  @moduledoc """
  Builds canonical-style projection input maps from persisted bill payment resources.

  Bill payments currently persist their core fields directly on the Ash resource,
  while richer canonical fields such as allocations live on the latest payload.
  This adapter merges those sources for API, dataset, and list consumers.
  """

  alias Backfill.Canonical.PaymentMethodType
  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.BillPaymentProjectionMetadata

  @list_attributes ~w(
    source_id source_system payment_number payment_date vendor_id bill_id
    amount currency payment_method payment_method_type status approval_status
  )a

  @doc "Bill payment attributes for list rows."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    current = current_bill_payment_fields(document)
    allocations = effective_allocations(payload, current)

    %{
      "source_id" => payload["source_id"] || current["source_id"],
      "source_system" => payload["source_system"] || current["source_system"],
      "connection_id" => payload["connection_id"] || current["connection_id"],
      "vendor_id" => payload["vendor_id"] || current["vendor_id"],
      "bill_id" => payload["bill_id"] || current["bill_id"] || allocation_bill_id(allocations),
      "payment_number" => payload["payment_number"] || current["payment_number"],
      "amount" => payload["amount"] || current["amount"],
      "currency" => payload["currency"] || current["currency"],
      "payment_date" => payload["payment_date"] || current["payment_date"],
      "payment_method" => payload["payment_method"] || current["payment_method"],
      "payment_method_type" =>
        payload["payment_method_type"] || current["payment_method_type"] ||
          PaymentMethodType.normalize(payload["payment_method"] || current["payment_method"]),
      "payment_method_details" =>
        payload["payment_method_details"] || current["payment_method_details"] || %{},
      "status" => payload["status"] || current["status"],
      "approval_status" => payload["approval_status"] || current["approval_status"],
      "is_1099_eligible" =>
        if Map.has_key?(payload, "is_1099_eligible") do
          payload["is_1099_eligible"]
        else
          current["is_1099_eligible"]
        end,
      "form_1099_type" => payload["form_1099_type"] || current["form_1099_type"],
      "allocations" => allocations,
      "metadata" => payload["metadata"] || current["metadata"] || %{}
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(opts)
    |> BillPaymentProjectionMetadata.serialize_row()
  end

  defp current_bill_payment_fields(document) do
    %{
      "source_id" => Map.get(document, :source_id),
      "source_system" => Map.get(document, :source_system),
      "connection_id" => Map.get(document, :connection_id),
      "vendor_id" => Map.get(document, :vendor_id),
      "bill_id" => Map.get(document, :bill_id),
      "payment_number" => Map.get(document, :payment_number),
      "amount" => Map.get(document, :amount),
      "currency" => Map.get(document, :currency),
      "payment_date" => Map.get(document, :payment_date),
      "payment_method" => Map.get(document, :payment_method),
      "payment_method_type" => Map.get(document, :payment_method_type),
      "payment_method_details" => Map.get(document, :payment_method_details) || %{},
      "status" => ProjectionSupport.stringify_status(Map.get(document, :status)),
      "approval_status" =>
        ProjectionSupport.stringify_status(Map.get(document, :approval_status)),
      "is_1099_eligible" => Map.get(document, :is_1099_eligible),
      "form_1099_type" => Map.get(document, :form_1099_type),
      "metadata" => Map.get(document, :metadata) || %{}
    }
  end

  defp effective_allocations(payload, current) do
    case normalize_allocations(payload["allocations"]) do
      [] ->
        build_single_allocation(
          payload["bill_id"] || current["bill_id"],
          payload["amount"] || current["amount"],
          payload["payment_date"] || current["payment_date"]
        )

      allocations ->
        allocations
    end
  end

  defp normalize_allocations(allocations) when is_list(allocations) do
    Enum.map(allocations, &normalize_allocation/1)
  end

  defp normalize_allocations(_), do: []

  defp normalize_allocation(%{} = allocation) do
    %{
      "bill_id" => map_value(allocation, "bill_id"),
      "amount" => map_value(allocation, "amount"),
      "allocated_on" =>
        map_value(allocation, "allocated_on") || map_value(allocation, "allocated_at")
    }
  end

  defp normalize_allocation(_), do: %{}

  defp build_single_allocation(nil, _amount, _payment_date), do: []
  defp build_single_allocation("", _amount, _payment_date), do: []

  defp build_single_allocation(bill_id, amount, payment_date) do
    [
      %{
        "bill_id" => bill_id,
        "amount" => amount,
        "allocated_on" => payment_date
      }
    ]
  end

  defp allocation_bill_id([%{"bill_id" => bill_id} | _]), do: bill_id
  defp allocation_bill_id(_), do: nil

  defp map_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(map, key)
  end
end
