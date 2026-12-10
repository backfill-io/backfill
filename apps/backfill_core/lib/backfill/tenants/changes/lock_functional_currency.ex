# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Tenants.Changes.LockFunctionalCurrency do
  @moduledoc "Prevents ordinary functional-currency changes after ledger posting."
  use Ash.Resource.Change

  alias Ash.{Changeset, Query}
  alias Backfill.Domains.Platform
  alias Backfill.Resources.Finance.JournalEntry
  alias Backfill.Resources.Tenant

  require Query

  @impl true
  def change(changeset, _opts, context) do
    Changeset.before_action(changeset, fn changeset ->
      tenant_id = changeset.data.id
      # The authorized currency update needs the tenant lock and a posting check even for writers
      # who cannot read the ledger. Both reads stay within the tenant being updated.
      opts = Ash.Scope.to_opts(context, tenant: tenant_id, authorize?: false)
      query = Tenant |> Query.select(:id) |> Query.lock(:for_update)

      with {:ok, _tenant} <- Platform.get_tenant(tenant_id, Keyword.put(opts, :query, query)),
           {:ok, false} <- Ash.exists(Query.filter(JournalEntry, status == :posted), opts) do
        changeset
      else
        {:ok, true} ->
          Changeset.add_error(changeset,
            field: :functional_currency,
            message:
              "cannot change after the first posted journal entry; use a controlled conversion"
          )

        {:error, error} ->
          Changeset.add_error(changeset, error)
      end
    end)
  end
end
