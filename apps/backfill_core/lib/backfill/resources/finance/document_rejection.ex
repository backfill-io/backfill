# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.DocumentRejection do
  @moduledoc "Validates and records rejection using the locked document supplied by the reject action."
  use Ash.Resource.Validation

  @impl true
  def validate(%{data: %{approval_status: :pending_approval}}, _opts, _context), do: :ok

  def validate(%{data: %{approval_status: status}}, opts, _context) do
    documents = Keyword.fetch!(opts, :documents)

    {:error,
     field: :approval_status, message: "can only reject pending #{documents}, got: #{status}"}
  end

  def mark_rejected(changeset, _context) do
    Ash.Changeset.force_change_attribute(changeset, :approval_status, :rejected)
  end
end
