# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.CurrencyConfirmation do
  @moduledoc """
  Lets a company administrator record the currency of posted entries that have none.

  A person can only confirm the company's own currency. Entries whose records point
  to another currency, or disagree, stay unresolved because no exchange rate was saved.
  Amounts, accounts and dates never change.
  """

  alias Backfill.Audit
  alias Backfill.Ledger.CurrencyHistory
  alias Backfill.Permissions
  alias Backfill.UserManagement

  @type review :: %{
          currency: String.t(),
          confirmable: [Ecto.UUID.t()],
          entries: %{Ecto.UUID.t() => map()},
          digest: String.t()
        }

  @doc "Describes which entries can be confirmed, bound to their current contents."
  @spec review(Ecto.UUID.t(), Backfill.Actor.t(), [Ecto.UUID.t()]) :: review()
  def review(tenant_id, actor, entry_ids) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")
    known = CurrencyHistory.categorize_entries(tenant_id, entry_ids)

    # An entry can also be unresolved because a classified line lost its valuation.
    missing = %{category: :other_unresolved, evidence_currency: nil}
    entries = Map.new(entry_ids, &{&1, Map.get(known, &1, missing)})

    confirmable =
      for {id, %{category: category}} <- entries,
          category in [:provable_same, :attestable],
          do: id

    plan = CurrencyHistory.plan_tenant!(tenant_id, confirmable)

    %{
      currency: plan.functional_currency,
      confirmable: confirmable,
      entries: entries,
      digest: plan.target_digest
    }
  end

  @doc "Records the reviewed entries in the company's currency, unless any of them changed."
  @spec confirm(Ecto.UUID.t(), Backfill.Actor.t(), review()) ::
          {:ok, non_neg_integer()} | {:error, :forbidden | :changed}
  def confirm(_tenant_id, _actor, %{confirmable: []}), do: {:error, :changed}

  def confirm(tenant_id, %{user: %{id: user_id} = user} = actor, review) do
    with :ok <- UserManagement.authorize_tenant_admin(tenant_id, actor),
         {:ok, count} <- classify(tenant_id, user_id, review) do
      Audit.log(tenant_id, %{
        actor_type: "user",
        actor_id: user_id,
        actor_label: user.name || user.email,
        action: "journal_entry.currency_confirmed",
        resource_type: "journal_entry",
        summary: "Confirmed #{review.currency} for #{count} journal entries",
        metadata: %{
          entry_ids: review.confirmable,
          currency: review.currency,
          plan_digest: review.digest
        }
      })

      {:ok, count}
    end
  end

  def confirm(_tenant_id, _actor, _review), do: {:error, :forbidden}

  defp classify(tenant_id, user_id, review) do
    attested = Enum.count(review.confirmable, &(review.entries[&1].category == :attestable))

    result =
      CurrencyHistory.classify_tenant!(tenant_id,
        entry_ids: review.confirmable,
        expected_plan_digest: review.digest,
        attested_currency: review.currency,
        expected_attestable_count: attested,
        attestation_ref: "user:#{user_id}"
      )

    {:ok, result.resolved + result.attested}
  rescue
    # The plan no longer matches what the person reviewed. Nothing was written.
    ArgumentError -> {:error, :changed}
  end
end
