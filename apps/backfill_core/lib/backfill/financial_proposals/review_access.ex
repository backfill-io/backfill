# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.ReviewAccess do
  @moduledoc "Human proposal permissions are independent of API grants and direct command access."

  use Ash.Policy.SimpleCheck
  alias Backfill.{Actor, Permissions}

  def session(%Actor{user: %{id: _}, api_client_id: nil} = actor) do
    if has?(actor, "proposals:review") and has?(actor, "finance:read"),
      do: :ok,
      else: {:error, :forbidden}
  end

  def session(_), do: {:error, :forbidden}

  def allowed?(actor, kind), do: session(actor) == :ok and granted?(actor, kind)

  defp granted?(actor, :journal_entry), do: has?(actor, "ledger:write")

  defp granted?(actor, kind) when kind in [:invoice_import, :payment],
    do: has?(actor, "finance:write")

  defp granted?(actor, kind) when kind in [:bank_category, :bank_deposit],
    do: Enum.all?(~w(finance:write banking:read banking:write), &has?(actor, &1))

  defp granted?(_, _), do: false
  defp has?(actor, grant), do: Permissions.has_permission?(actor, grant)

  def describe(_), do: "the journal reviewer owns this operator draft in this company"

  def match?(actor, %{changeset: cs}, _) do
    allowed?(actor, :journal_entry) and
      Ash.Changeset.get_attribute(cs, :kind) == :journal_entry and
      Ash.Changeset.get_attribute(cs, :origin) == :operator and
      Ash.Changeset.get_attribute(cs, :proposed_by_id) == actor.user.id and
      Ash.Changeset.get_attribute(cs, :tenant_id) == actor.tenant.id
  end

  def match?(_, _, _), do: false
end
