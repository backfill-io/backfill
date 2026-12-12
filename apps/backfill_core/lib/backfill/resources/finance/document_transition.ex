# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.DocumentTransition do
  @moduledoc "Ash changes for finance documents whose status may change after the caller's read."

  alias Ash.Changeset

  # Match exactly the state used to validate this action, even when more than
  # one source state is legal. A competing transition then yields StaleRecord.
  def guard_status(changeset, fields \\ [:approval_status]) do
    Changeset.filter(changeset, Map.new(fields, &{&1, Map.fetch!(changeset.data, &1)}))
  end

  def guard_approval_change(changeset, _context) do
    if Changeset.changing_attribute?(changeset, :approval_status),
      do: guard_status(changeset),
      else: changeset
  end

  def submit(%{data: %{approval_status: :draft}} = changeset, _documents) do
    changeset
    |> guard_status()
    |> Changeset.force_change_attribute(:approval_status, :pending_approval)
    |> Changeset.force_change_attribute(:submitted_at, accepted_at(changeset))
  end

  def submit(changeset, documents) do
    Changeset.add_error(changeset,
      field: :approval_status,
      message: "can only submit draft #{documents}, got: #{changeset.data.approval_status}"
    )
  end

  def approve(changeset, field \\ :approval_status) do
    changeset
    |> guard_status([field])
    |> Changeset.force_change_attribute(field, :approved)
    |> Changeset.force_change_attribute(:approved_at, accepted_at(changeset))
    |> Changeset.force_change_attribute(
      :approved_by,
      Changeset.get_argument(changeset, :approved_by)
    )
  end

  defp accepted_at(changeset) do
    Changeset.get_argument(changeset, :provenance_accepted_at) || DateTime.utc_now()
  end
end
