# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Changes.CheckGLStatementCurrency do
  @moduledoc "Keeps GL statement balances and adjustment postings in the same currency."
  use Ash.Resource.Change

  alias Ash.{Changeset, Query}
  alias Backfill.Domains.Platform
  alias Backfill.Resources.Tenant
  import Ash.Expr, only: [expr: 1]

  @impl true
  def change(changeset, _opts, context) do
    Changeset.before_action(changeset, fn changeset ->
      tenant_id = Changeset.get_attribute(changeset, :tenant_id)
      # The currency setting takes the corresponding write lock before checking for postings.
      query = Tenant |> Query.select(:functional_currency) |> Query.lock("FOR SHARE")
      opts = Ash.Scope.to_opts(context, tenant: tenant_id, query: query)

      case Platform.get_tenant(tenant_id, opts) do
        {:ok, tenant} -> check_currency(changeset, tenant.functional_currency)
        {:error, error} -> Changeset.add_error(changeset, error)
      end
    end)
  end

  defp check_currency(changeset, currency) do
    statement = Changeset.get_attribute(changeset, :statement_currency)
    functional = Changeset.get_attribute(changeset, :functional_currency)

    cond do
      statement != currency or functional != currency ->
        recovery =
          if changeset.action_type == :create,
            do: "Refresh the register and start again.",
            else: "Discard this draft, refresh the register and start a new reconciliation."

        Changeset.add_error(changeset,
          field: :functional_currency,
          message:
            "The statement uses #{statement} with book balances in #{functional}. " <>
              "The ledger currently uses #{currency}. #{recovery}"
        )

      changeset.action_type == :update ->
        # Direct callers can supply a draft read before its stored currencies changed.
        Changeset.filter(
          changeset,
          expr(statement_currency == ^currency and functional_currency == ^currency)
        )

      true ->
        changeset
    end
  end
end
