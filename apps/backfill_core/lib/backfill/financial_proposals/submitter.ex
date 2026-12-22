# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Submitter do
  @moduledoc "Restricts the three proposal staging actions to a scoped client of this tenant."
  use Ash.Policy.SimpleCheck

  alias Backfill.Actor

  def describe(_opts), do: "the proposing API client belongs to this company"

  def match?(actor, %{changeset: changeset}, opts) do
    allowed =
      authorized?(actor) or
        (opts[:operator] == true and
           Backfill.FinancialProposals.can_write(actor, :operator) == :ok)

    allowed and Ash.Changeset.get_attribute(changeset, :tenant_id) == actor.tenant.id
  end

  def authorized?(%Actor{user: nil, api_client_id: id, tenant: %{id: tenant_id}, scopes: scopes})
      when is_binary(id) and is_binary(tenant_id) and is_list(scopes) do
    "proposals:write" in scopes and match?({:ok, _}, Ecto.UUID.cast(id))
  end

  def authorized?(_), do: false
end
