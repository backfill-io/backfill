# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Stripe.FinancialConnections.AccountLink do
  @moduledoc "Persists ownership-verified provider accounts from callbacks, webhooks, and deferred jobs."

  alias Ash.Error.Invalid.MultipleResults
  alias Backfill.Domains.Banking
  alias Backfill.Finance.BankAccountService
  alias Backfill.Permissions
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, BankAccount}
  alias Backfill.Stripe.FinancialConnections.TransactionTransformer
  alias Backfill.TenantContext
  alias Backfill.Workers.FcAccountLinkWorker

  def link_accounts(accounts, tenant_id, actor) do
    if Permissions.permitted_in_tenant?(actor, tenant_id, "banking:write") do
      scope = [tenant: tenant_id, actor: actor, authorize?: true]
      transaction(tenant_id, fn -> link_all(accounts, scope, []) end)
    else
      {:error, :forbidden}
    end
  end

  defp link_all([], _scope, records), do: {:ok, Enum.reverse(records)}

  defp link_all([account | accounts], scope, records) do
    with {:ok, record} <- link_or_defer(account, scope) do
      link_all(accounts, scope, [record | records])
    end
  end

  def sync_account(account, tenant_id) do
    # Event handlers and deferred jobs have already verified the provider's ownership.
    scope = [tenant: tenant_id, authorize?: false]

    transaction(tenant_id, fn ->
      with {:ok, candidate} <- find_candidate(account, scope) do
        sync_candidate(candidate, account, scope)
      end
    end)
  end

  # Unlink clears the provider ID. A matching fingerprint alone cannot distinguish
  # a delayed account.created event from a user's new connection.
  defp sync_candidate(
         %{
           source_system: "stripe_financial_connections",
           source_id: "unlinked-" <> id,
           id: id,
           status: :inactive
         },
         _account,
         _scope
       ),
       do: {:ok, :awaiting_relink}

  defp sync_candidate(candidate, account, scope) do
    with {:ok, bank} <- claim(candidate, account, %{}, scope) do
      ingest(account, bank, scope)
    end
  end

  defp transaction(tenant_id, fun) do
    result =
      TenantContext.with(tenant_id, fn ->
        Ash.transact(
          [BankAccount, Account],
          fn ->
            Repo.advisory_xact_lock("financial_connections_link", tenant_id)
            fun.()
          end,
          tenant: tenant_id
        )
      end)

    case result do
      {:ok, response} -> response
      {:error, _} = error -> error
    end
  end

  defp link_or_defer(account, scope) do
    with {:ok, bank} <- find_candidate(account, scope) do
      link_candidate(bank, account, scope)
    end
  end

  defp link_candidate(nil, account, scope) do
    case ingest(account, nil, scope) do
      {:error, :currency_unavailable} ->
        case FcAccountLinkWorker.enqueue(account["id"], scope[:tenant]) do
          {:ok, pending} -> {:ok, pending}
          {:error, :transient, reason} -> {:error, reason}
        end

      result ->
        result
    end
  end

  defp link_candidate(bank, account, scope) do
    attrs = %{status: :active, institution_name: institution(account) || bank.institution_name}
    claim(bank, account, attrs, scope)
  end

  defp find_candidate(account, scope) do
    provider_id = account["id"]
    type = TransactionTransformer.map_account_type(account["subcategory"])

    with {:ok, candidates} <-
           Banking.financial_connections_link_candidates(
             provider_id,
             institution(account),
             account["last4"],
             type,
             Keyword.put(scope, :query, lock: :for_update)
           ) do
      case candidates do
        [%{source_system: "stripe_financial_connections", source_id: ^provider_id} = exact | _] ->
          {:ok, exact}

        [manual] ->
          {:ok, manual}

        [] ->
          {:ok, nil}

        [_first, _second] ->
          {:error, MultipleResults.exception(count: 2, at_least?: true)}
      end
    end
  end

  defp claim(nil, _account, _attrs, _scope), do: {:ok, nil}

  defp claim(bank, account, attrs, scope) do
    attrs =
      Map.merge(attrs, %{source_system: "stripe_financial_connections", source_id: account["id"]})

    if Map.take(bank, Map.keys(attrs)) == attrs,
      do: {:ok, bank},
      else: Banking.update_bank_account(bank, attrs, scope)
  end

  defp ingest(account, bank, scope) do
    tenant_id = scope[:tenant]

    with {:ok, _currency} <- TransactionTransformer.account_currency(account) do
      canonical = TransactionTransformer.to_bank_account(account, tenant_id: tenant_id)

      persist_canonical(canonical, bank, scope)
    end
  end

  defp persist_canonical(canonical, %{gl_account_id: gl_id}, scope) when not is_nil(gl_id) do
    canonical = Map.put(canonical, "gl_account_id", gl_id)
    Banking.ingest_bank_account(%{tenant_id: scope[:tenant], canonical: canonical}, scope)
  end

  defp persist_canonical(canonical, _bank, scope) do
    with {:ok, %{bank_account: bank}} <-
           BankAccountService.create_with_gl_account(canonical, scope[:tenant], scope) do
      {:ok, bank}
    end
  end

  defp institution(account),
    do: account["institution_name"] || get_in(account, ["institution", "name"])
end
