# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BankFeedsController do
  @moduledoc """
  API controller for bank feeds operations.

  Provides endpoints for:
  - Creating Stripe Financial Connections sessions for account linking
  - Handling FC account linked callbacks
  """
  use BackfillWeb, :controller

  alias Backfill.Banking.ProviderEligibility
  alias Backfill.Domains.Banking
  alias Backfill.Finance.BankAccountService
  alias Backfill.Permissions
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, BankAccount}
  alias Backfill.Stripe.Config, as: StripeConfig
  alias Backfill.Stripe.FinancialConnections.Client, as: StripeClient
  alias Backfill.Stripe.FinancialConnections.Ownership
  alias Backfill.Stripe.FinancialConnections.TransactionTransformer
  alias Backfill.TenantContext
  alias Backfill.Workers.FcAccountLinkWorker

  require Logger

  @doc """
  Creates a Stripe Financial Connections session for account linking.

  Uses Backfill's platform Stripe credentials.

  Returns:
  - `client_secret` - The FC session client secret for Stripe.js
  - `session_id` - The FC session ID
  - `publishable_key` - The Stripe publishable key for Stripe.js
  """
  def create_fc_session(conn, params) do
    with {:ok, tenant, tenant_id} <- authenticated_tenant(conn, params),
         :ok <- require_banking_write(conn, tenant_id),
         {:ok, api_key, publishable_key} <- bank_link_config(),
         {:ok, fc_session} <- create_platform_session(api_key, tenant_id, tenant) do
      Logger.info("Platform FC session created",
        session_id: fc_session["id"],
        tenant_id: tenant_id
      )

      json(conn, %{
        client_secret: fc_session["client_secret"],
        session_id: fc_session["id"],
        publishable_key: publishable_key
      })
    else
      {:error, :bank_link_not_configured} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{error: "Bank linking is not configured. Please contact support."})

      {:error, :bank_country_unsupported} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Bank linking is not enabled for this tenant country and capability."})

      {:error, status, message} ->
        conn
        |> put_status(status)
        |> json(%{error: message})

      {:error, reason} ->
        Logger.error("Failed to create platform FC session", reason: inspect(reason))

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "Failed to create session"})
    end
  end

  @doc """
  Handles the callback after accounts are linked via Stripe.js.

  Creates BankAccount records for each linked account.
  """
  def fc_accounts_linked(conn, %{"accounts" => account_ids} = params) when is_list(account_ids) do
    with {:ok, _tenant, tenant_id} <- authenticated_tenant(conn, params),
         :ok <- require_banking_write(conn, tenant_id),
         api_key <- StripeConfig.api_key(),
         false <- blank?(api_key),
         {:ok, accounts} <- Ownership.fetch_accounts(account_ids, tenant_id, api_key),
         {:ok, results, pending} <-
           create_platform_bank_accounts(api_key, accounts, tenant_id, conn.assigns[:actor]) do
      json(conn, %{
        success: true,
        accounts_created: length(results),
        accounts_pending: length(pending),
        accounts: Enum.map(results, &format_bank_account/1)
      })
    else
      true ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{error: "Bank linking is not configured"})

      {:error, status, message} ->
        conn
        |> put_status(status)
        |> json(%{error: message})

      {:error, :account_ownership_mismatch} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "Bank account ownership could not be verified"})

      {:error, _reason} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{error: "Bank account ownership verification is unavailable"})
    end
  end

  def fc_accounts_linked(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Missing accounts"})
  end

  # Private functions

  defp bank_link_config do
    api_key = StripeConfig.api_key()

    publishable_key =
      Application.get_env(:backfill_core, :stripe_publishable_key) ||
        System.get_env("STRIPE_PUBLISHABLE_KEY")

    if blank?(api_key) or blank?(publishable_key) do
      {:error, :bank_link_not_configured}
    else
      {:ok, api_key, publishable_key}
    end
  end

  defp format_bank_account(bank_account) do
    %{
      id: bank_account.id,
      name: bank_account.name,
      institution_name: bank_account.institution_name,
      mask: bank_account.mask,
      account_type: bank_account.account_type,
      current_balance: bank_account.current_balance
    }
  end

  defp authenticated_tenant(conn, params) do
    case conn.assigns[:current_tenant] do
      %{id: tenant_id} = tenant ->
        case Map.get(params, "tenant_id") do
          nil -> {:ok, tenant, tenant_id}
          ^tenant_id -> {:ok, tenant, tenant_id}
          _mismatch -> {:error, :forbidden, "Tenant mismatch"}
        end

      _ ->
        {:error, :unauthorized, "Unauthorized"}
    end
  end

  defp require_banking_write(conn, tenant_id) do
    if Permissions.permitted_in_tenant?(conn.assigns[:actor], tenant_id, "banking:write") do
      :ok
    else
      {:error, :forbidden, "This endpoint requires banking write access"}
    end
  end

  defp blank?(value), do: is_nil(value) or value == ""

  defp create_platform_session(api_key, tenant_id, tenant) do
    customer_metadata = %{
      tenant_id: tenant_id,
      tenant_name: tenant.name || "Unknown",
      purpose: "platform_financial_connections"
    }

    with {:ok, countries} <-
           ProviderEligibility.countries(:stripe_financial_connections, tenant),
         {:ok, %{"id" => customer_id}} <-
           StripeClient.create_customer(
             %{name: tenant.name || "Backfill User", metadata: customer_metadata},
             api_key
           ) do
      params = %{
        account_holder: %{type: "customer", customer: customer_id},
        permissions: ["balances", "ownership", "transactions"],
        prefetch: ["balances"],
        filters: %{countries: countries}
      }

      Logger.info("Creating platform FC session", params: inspect(params))

      case StripeClient.create_session(params, api_key) do
        {:ok, body} when is_map(body) -> {:ok, body}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :bank_country_unsupported} = error ->
        error

      {:error, reason} ->
        Logger.error("Failed to create platform FC customer", error: inspect(reason))
        {:error, reason}
    end
  end

  defp create_platform_bank_accounts(api_key, accounts, tenant_id, actor)
       when is_list(accounts) do
    stored =
      TenantContext.with(tenant_id, fn ->
        Ash.transact(
          [BankAccount, Account],
          fn ->
            # Serialize callbacks for this tenant, including the case where neither a feed nor
            # its GL exists yet. Provider requests stay outside the transaction.
            Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
              "fc-link:" <> tenant_id
            ])

            Enum.reduce_while(accounts, [], fn account, records ->
              case upsert_platform_bank_account(account, tenant_id, actor) do
                {:ok, record} -> {:cont, [record | records]}
                {:error, _} = error -> {:halt, error}
              end
            end)
          end,
          tenant: tenant_id
        )
      end)

    case stored do
      {:ok, records} ->
        {pending, linked} =
          records
          |> Enum.reverse()
          |> Enum.split_with(&match?(%{status: :pending, fc_account_id: _}, &1))

        Enum.each(linked, &subscribe_platform_bank_account(api_key, &1.source_id, &1.id))
        {:ok, linked, pending}

      {:error, %Ash.Error.Invalid.MultipleResults{}} ->
        {:error, :conflict, "Multiple bank accounts match this Financial Connections account"}

      {:error, reason} ->
        Logger.error("Could not link Financial Connections accounts",
          tenant_id: tenant_id,
          reason: inspect(reason)
        )

        {:error, :service_unavailable, "Bank account linking is unavailable"}
    end
  end

  defp subscribe_platform_bank_account(api_key, account_id, bank_account_id) do
    case StripeClient.subscribe_account(account_id, ["transactions"], api_key) do
      {:ok, _account} ->
        Logger.info("Subscribed FC account to transaction refreshes",
          fc_account_id: account_id,
          bank_account_id: bank_account_id
        )

        :ok

      {:error, reason} ->
        Logger.warning("Failed to subscribe FC account to transaction refreshes",
          fc_account_id: account_id,
          bank_account_id: bank_account_id,
          reason: inspect(reason)
        )

        :ok
    end
  end

  defp upsert_platform_bank_account(fc_account, tenant_id, actor) do
    institution = fc_account["institution_name"] || get_in(fc_account, ["institution", "name"])
    provider_id = fc_account["id"]
    mask = fc_account["last4"]
    type = TransactionTransformer.map_account_type(fc_account["subcategory"])

    with {:ok, candidates} <-
           Banking.financial_connections_link_candidates(provider_id, institution, mask, type,
             tenant: tenant_id,
             actor: actor,
             authorize?: true,
             query: [lock: :for_update]
           ) do
      case candidates do
        [%{source_system: "stripe_financial_connections", source_id: ^provider_id} = existing | _] ->
          # A provider ID is conclusive even if the bank's display details now differ.
          activate_link(existing, provider_id, institution, tenant_id, actor)

        [existing] ->
          activate_link(existing, provider_id, institution, tenant_id, actor)

        [] ->
          create_platform_bank_account(fc_account, tenant_id, actor)

        [_first, _second] ->
          {:error, Ash.Error.Invalid.MultipleResults.exception(count: 2, at_least?: true)}
      end
    end
  end

  defp activate_link(existing, provider_id, institution, tenant_id, actor) do
    attrs = %{
      source_system: "stripe_financial_connections",
      source_id: provider_id,
      institution_name: institution || existing.institution_name,
      status: :active
    }

    if Map.take(existing, Map.keys(attrs)) == attrs do
      {:ok, existing}
    else
      Banking.update_bank_account(existing, attrs,
        tenant: tenant_id,
        actor: actor,
        authorize?: true
      )
    end
  end

  defp create_platform_bank_account(fc_account, tenant_id, actor) do
    with {:ok, _currency} <- TransactionTransformer.account_currency(fc_account),
         canonical <- TransactionTransformer.to_bank_account(fc_account, tenant_id: tenant_id),
         {:ok, %{bank_account: bank_account}} <-
           BankAccountService.create_with_gl_account(canonical, tenant_id, actor: actor) do
      {:ok, bank_account}
    else
      {:error, :currency_unavailable} ->
        case FcAccountLinkWorker.enqueue(fc_account["id"], tenant_id) do
          {:ok, pending} -> {:ok, pending}
          {:error, :transient, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
