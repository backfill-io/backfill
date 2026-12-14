# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.PaymentProjectionData do
  @moduledoc """
  Builds canonical-style projection input maps from persisted payment resources.

  Payment projections still need a small adapter because some payment fields only
  exist on the latest canonical payload while others are persisted directly on
  the Ash resource. This module merges those sources so API, dataset, and export
  consumers can all project from one shape.
  """

  alias Backfill.Canonical.PaymentMethodType
  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.PaymentProjectionMetadata

  @list_attributes ~w(
    id source_id source_system occurred_at customer_id
    payment_method payment_method_type amount currency status
  )a

  @doc "Payment attributes for list rows. The query loads the customer and latest version separately."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    current = current_payment_fields(document)
    allocations = payload["allocations"] || current["allocations"] || []

    invoice_id =
      case allocations do
        [%{"invoice_id" => invoice_id} | _] -> invoice_id
        [%{"invoiceId" => invoice_id} | _] -> invoice_id
        [%{invoice_id: invoice_id} | _] -> invoice_id
        _ -> payload["invoice_id"] || current["invoice_id"]
      end

    %{
      "source_id" => payload["source_id"] || current["source_id"],
      "source_system" => payload["source_system"] || current["source_system"],
      "connection_id" => payload["connection_id"] || current["connection_id"],
      "amount" => payload["amount"] || current["amount"],
      "currency" => payload["currency"] || current["currency"],
      "status" => payload["status"] || current["status"],
      "customer_id" => payload["customer_id"] || current["customer_id"],
      "invoice_id" => invoice_id,
      "payment_method" => payload["payment_method"] || current["payment_method"],
      "payment_method_type" =>
        payload["payment_method_type"] || current["payment_method_type"] ||
          PaymentMethodType.normalize(payload["payment_method"] || current["payment_method"]),
      "payment_method_details" =>
        payload["payment_method_details"] || current["payment_method_details"] || %{},
      "reference_number" => payload["reference_number"] || current["reference_number"],
      "memo" => payload["memo"] || current["memo"],
      "deposit_to_account_id" =>
        payload["deposit_to_account_id"] || current["deposit_to_account_id"],
      "deposit_to_account_code" =>
        payload["deposit_to_account_code"] || current["deposit_to_account_code"],
      "fees" => payload["fees"] || current["fees"],
      "net_amount" => payload["net_amount"] || current["net_amount"],
      "exchange_rate" => payload["exchange_rate"] || current["exchange_rate"],
      "occurred_at" => payload["occurred_at"] || current["occurred_at"],
      "settled_at" => payload["settled_at"] || current["settled_at"],
      "allocations" => allocations,
      "dimensions" => payload["dimensions"] || current["dimensions"] || %{},
      "metadata" => payload["metadata"] || current["metadata"] || %{}
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(opts)
    |> PaymentProjectionMetadata.serialize_row()
  end

  defp current_payment_fields(document) do
    %{
      "source_id" => Map.get(document, :source_id),
      "source_system" => Map.get(document, :source_system),
      "connection_id" => Map.get(document, :connection_id),
      "amount" => Map.get(document, :amount),
      "currency" => Map.get(document, :currency),
      "status" => ProjectionSupport.stringify_status(Map.get(document, :status)),
      "customer_id" => customer_source_id(document),
      "invoice_id" => Map.get(document, :invoice_id),
      "payment_method" => Map.get(document, :payment_method),
      "payment_method_type" => Map.get(document, :payment_method_type),
      "payment_method_details" => Map.get(document, :payment_method_details) || %{},
      "reference_number" => nil,
      "memo" => nil,
      "deposit_to_account_id" => Map.get(document, :deposit_account_id),
      "deposit_to_account_code" => nil,
      "fees" => Map.get(document, :fee_amount),
      "net_amount" => Map.get(document, :net_amount),
      "exchange_rate" => Map.get(document, :exchange_rate),
      "occurred_at" => Map.get(document, :occurred_at),
      "settled_at" => nil,
      "allocations" => [],
      "dimensions" => %{},
      "metadata" => Map.get(document, :metadata) || %{}
    }
  end

  defp customer_source_id(document) do
    case Map.get(document, :customer) do
      %{source_id: source_id} when is_binary(source_id) -> source_id
      _ -> Map.get(document, :customer_id)
    end
  end
end
