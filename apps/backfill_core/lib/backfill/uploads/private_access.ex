# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Uploads.PrivateAccess do
  @moduledoc "Restricts chat uploads to their owners and proposal evidence to authorized reviews."
  use Ash.Policy.FilterCheck

  def describe(_opts),
    do: "upload is visible outside a financial proposal and any private chat belongs to this user"

  def filter(%{user: %{id: user_id}}, _context, _opts) do
    expr(
      is_nil(meta["purpose"]) or meta["purpose"] not in ["assistant", "financial_proposal"] or
        (meta["purpose"] == "assistant" and meta["user_id"] == ^user_id)
    )
  end

  def filter(_, _, _) do
    expr(is_nil(meta["purpose"]) or meta["purpose"] not in ["assistant", "financial_proposal"])
  end

  def private?(%{meta: %{"purpose" => purpose}})
      when purpose in ["assistant", "financial_proposal"], do: true

  def private?(_), do: false
end
