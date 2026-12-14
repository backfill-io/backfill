# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.AccountProjectionData do
  @moduledoc """
  Builds projection input maps from persisted account resources.
  """

  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.AccountProjectionMetadata

  @list_attributes ~w(
    id source_id name code type sub_type slot subsidiary_id description active source_system
  )a

  @doc "Account attributes for list rows. The query joins the parent name separately."
  def list_attributes, do: @list_attributes

  def from_document(document) do
    %{
      "id" => Map.get(document, :id),
      "account_id" => Map.get(document, :source_id),
      "name" => Map.get(document, :name),
      "code" => Map.get(document, :code),
      "type" => Map.get(document, :type),
      "sub_type" => Map.get(document, :sub_type),
      "slot" => Map.get(document, :slot),
      "subsidiary_id" => Map.get(document, :subsidiary_id),
      "description" => Map.get(document, :description),
      "active" => Map.get(document, :active),
      "parent_name" => Map.get(document, :parent_name),
      "source_system" => Map.get(document, :source_system)
    }
  end

  def list_row(document) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document()
    |> AccountProjectionMetadata.serialize_row()
  end
end
