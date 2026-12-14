# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.VendorProjectionData do
  @moduledoc """
  Builds projection input maps from persisted vendor resources.
  """

  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.VendorProjectionMetadata

  @list_attributes ~w(
    id source_id source_system name email company_name phone currency
    default_expense_account_id accounts_payable_account_id category_ids
  )a

  @doc "Vendor attributes for list rows."
  def list_attributes, do: @list_attributes

  def from_document(document) do
    %{
      "id" => Map.get(document, :id),
      "vendor_id" => Map.get(document, :source_id),
      "name" => Map.get(document, :name),
      "email" => Map.get(document, :email),
      "company_name" => Map.get(document, :company_name),
      "phone" => Map.get(document, :phone),
      "currency" => Map.get(document, :currency),
      "default_expense_account_id" => Map.get(document, :default_expense_account_id),
      "accounts_payable_account_id" => Map.get(document, :accounts_payable_account_id),
      "category_ids" => Map.get(document, :category_ids),
      "source_system" => Map.get(document, :source_system)
    }
  end

  def list_row(document) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document()
    |> VendorProjectionMetadata.serialize_row()
  end
end
