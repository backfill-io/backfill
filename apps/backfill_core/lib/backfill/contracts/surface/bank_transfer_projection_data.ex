# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.BankTransferProjectionData do
  @moduledoc """
  Builds canonical-style projection input maps from persisted bank transfer resources.

  Bank transfers persist their operational fields on the Ash resource, while the
  latest canonical payload remains the source of truth for generated surfaces.
  This adapter merges both sources for API, dataset, and export consumers.
  """

  alias Backfill.Contracts.Surface.BankTransferProjectionMetadata
  alias Backfill.Contracts.ProjectionSupport

  @list_attributes ~w(
    id source_id source_system transfer_number transfer_date
    from_account_id to_account_id amount currency status memo
  )a

  @doc "Bank transfer attributes for list rows. The query loads both accounts separately."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    current = current_bank_transfer_fields(document)

    %{
      "id" => current["id"] || payload["id"],
      "source_id" => current["source_id"] || payload["source_id"],
      "source_system" => current["source_system"] || payload["source_system"],
      "transfer_number" => current["transfer_number"] || payload["transfer_number"],
      "amount" => current["amount"] || payload["amount"],
      "currency" => current["currency"] || payload["currency"],
      "transfer_date" => current["transfer_date"] || payload["transfer_date"],
      "memo" => current["memo"] || payload["memo"],
      "from_account_id" => current["from_account_id"] || payload["from_account_id"],
      "from_account_code" => current["from_account_code"] || payload["from_account_code"],
      "to_account_id" => current["to_account_id"] || payload["to_account_id"],
      "to_account_code" => current["to_account_code"] || payload["to_account_code"],
      "status" => current["status"] || payload["status"],
      "approved_at" => current["approved_at"] || payload["approved_at"],
      "approved_by" => current["approved_by"] || payload["approved_by"],
      "dimensions" => payload["dimensions"] || current["dimensions"] || %{},
      "metadata" => current["metadata"] || payload["metadata"] || %{}
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(opts)
    |> BankTransferProjectionMetadata.serialize_row()
  end

  defp current_bank_transfer_fields(document) do
    %{
      "id" => Map.get(document, :id),
      "source_id" => Map.get(document, :source_id),
      "source_system" => Map.get(document, :source_system),
      "transfer_number" => Map.get(document, :transfer_number),
      "amount" => Map.get(document, :amount),
      "currency" => Map.get(document, :currency),
      "transfer_date" => Map.get(document, :transfer_date),
      "memo" => Map.get(document, :memo),
      "from_account_id" =>
        document |> Map.get(:from_account_id) |> ProjectionSupport.stringify_id(),
      "from_account_code" => account_attribute(document, :from_account, :code),
      "to_account_id" => document |> Map.get(:to_account_id) |> ProjectionSupport.stringify_id(),
      "to_account_code" => account_attribute(document, :to_account, :code),
      "status" => ProjectionSupport.stringify_status(Map.get(document, :status)),
      "approved_at" => Map.get(document, :approved_at),
      "approved_by" => Map.get(document, :approved_by),
      "dimensions" => %{},
      "metadata" => Map.get(document, :metadata) || %{}
    }
  end

  defp account_attribute(document, relation, attribute) do
    case Map.get(document, relation) do
      %Ash.NotLoaded{} -> nil
      nil -> nil
      %{^attribute => value} -> value
      _ -> nil
    end
  end
end
