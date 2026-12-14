# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.AccountProjections do
  @moduledoc """
  Projection specs derived from the account contract for list and dataset surfaces.
  """

  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.Account, as: AccountContract

  @api_fields [
    :account_id,
    :name,
    :code,
    :type,
    :sub_type,
    :slot,
    :description,
    :active,
    :parent_name,
    :source_system
  ]

  @create_input_fields Enum.reject(@api_fields, &(&1 == :source_system))

  def list_view do
    ProjectionSupport.object_projection(
      :account_list_view,
      AccountContract,
      [
        :account_id,
        :name,
        :code,
        :type,
        :sub_type,
        :slot,
        :subsidiary_id,
        :description,
        :active,
        :parent_name,
        :source_system
      ]
    )
  end

  def api do
    ProjectionSupport.object_projection(
      :account_api,
      AccountContract,
      @api_fields,
      casing: :snake_case
    )
  end

  def create_input do
    ProjectionSupport.object_projection(
      :account_create_input,
      AccountContract,
      @create_input_fields
    )
  end

  def create_input_schema do
    ProjectionSupport.create_input_json_schema(create_input())
  end
end
