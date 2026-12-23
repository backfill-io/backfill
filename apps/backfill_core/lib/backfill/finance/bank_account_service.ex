# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.BankAccountService do
  @moduledoc """
  Service for bank account operations including GL account auto-creation.

  When a user links a bank account via Stripe Financial Connections,
  this service automatically creates a corresponding GL (Chart of Accounts)
  account and links them together.

  ## GL Account Mapping

  | Bank Account Type                   | GL Type   | GL Sub-Type             |
  |-------------------------------------|-----------|-------------------------|
  | checking, savings, money_market     | asset     | bank                    |
  | credit_card                         | liability | credit_card             |
  | line_of_credit                      | liability | other_current_liability |
  | loan                                | liability | long_term               |
  """

  alias Backfill.Domains.Banking
  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Platform
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Permissions
  alias Backfill.Resources.Finance.Account

  require Ash.Query
  require Logger

  @doc "Lists active bank/credit-card GL accounts not linked to a bank account UUID."
  def list_unlinked_gl_accounts(tenant_id, bank_accounts, opts) do
    linked_ids = for %{gl_account_id: id} <- bank_accounts, not is_nil(id), do: id

    query =
      Account
      |> Ash.Query.filter(
        active == true and id not in ^linked_ids and
          (slot in ["bank", "credit_card"] or sub_type in ["bank", "credit_card"])
      )

    with {:ok, accounts} <-
           Ledger.list_canonical_accounts(Keyword.merge(opts, tenant: tenant_id, query: query)) do
      {:ok, Enum.sort_by(accounts, fn account -> String.downcase(account.name || "") end)}
    end
  end

  @doc "Dated book balances keyed by readable linked or manual bank and card GL account ID."
  def book_balances(tenant_id, feeds, actor) do
    if Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read") do
      load_book_balances(tenant_id, feeds, actor)
    else
      %{}
    end
  end

  defp load_book_balances(tenant_id, feeds, actor) do
    today = Date.utc_today()

    functional_currency =
      Platform.get_tenant!(tenant_id, tenant: tenant_id, actor: actor).functional_currency

    linked_ids = feeds |> Enum.map(& &1.gl_account_id) |> Enum.reject(&is_nil/1)

    query =
      Account
      |> Ash.Query.filter(
        id in ^linked_ids or
          (active and (slot in ["bank", "credit_card"] or sub_type in ["bank", "credit_card"]))
      )
      |> Ash.Query.select([:id, :name, :type, :slot, :sub_type])

    gl_accounts = Ledger.list_canonical_accounts!(tenant: tenant_id, actor: actor, query: query)

    balances = AccountBalance.balances_as_of(tenant_id, gl_accounts, today)

    Map.new(gl_accounts, fn account ->
      {account.id,
       %{
         name: account.name,
         kind: account.sub_type || account.slot,
         amount: Map.get(balances, account.id),
         unresolved?: Map.fetch(balances, account.id) == {:ok, nil},
         currency: functional_currency,
         as_of: today
       }}
    end)
  end

  @doc """
  Creates or updates a bank account and auto-creates a linked GL account.

  ## Parameters

    - `canonical` - The canonical bank account data (map with string keys)
    - `tenant_id` - The tenant UUID
  ## Returns

    - `{:ok, %{bank_account: bank_account, gl_account: gl_account}}` on success
    - `{:error, reason}` on failure
  """
  def create_with_gl_account(canonical, tenant_id, opts \\ []) do
    institution_name = Map.get(canonical, "institution_name")
    account_name = Map.get(canonical, "name")
    account_type = Map.get(canonical, "account_type")
    mask = Map.get(canonical, "mask")

    # Compose a descriptive GL account name
    gl_name = compose_gl_account_name(institution_name, account_name, account_type, mask)
    {gl_type, gl_sub_type} = gl_account_mapping(account_type)

    with {:ok, bank_opts} <- bank_write_options(tenant_id, opts),
         {:ok, gl_account} <-
           do_find_or_create_gl_account(
             gl_name,
             gl_type,
             gl_sub_type,
             tenant_id,
             Keyword.put(bank_opts, :authorize?, false)
           ),
         # Add the GL account ID to the canonical data
         canonical_with_gl = Map.put(canonical, "gl_account_id", gl_account.id),
         {:ok, bank_account} <-
           Banking.ingest_bank_account(
             %{tenant_id: tenant_id, canonical: canonical_with_gl},
             bank_opts
           ) do
      Logger.info("Created bank account with linked GL account",
        bank_account_id: bank_account.id,
        gl_account_id: gl_account.id,
        institution: institution_name
      )

      {:ok, %{bank_account: bank_account, gl_account: gl_account}}
    end
  end

  @doc """
  Maps bank account type to GL account type and sub-type.

  ## Returns

    `{type, sub_type}` tuple where:
    - `type` is "asset" or "liability"
    - `sub_type` is the specific GL sub-type
  """
  def gl_account_mapping("checking"), do: {"asset", "bank"}
  def gl_account_mapping("savings"), do: {"asset", "bank"}
  def gl_account_mapping("money_market"), do: {"asset", "bank"}
  def gl_account_mapping("credit_card"), do: {"liability", "credit_card"}
  def gl_account_mapping("line_of_credit"), do: {"liability", "other_current_liability"}
  def gl_account_mapping("loan"), do: {"liability", "long_term"}
  def gl_account_mapping(_other), do: {"asset", "bank"}

  @doc """
  Finds an existing GL account or creates a new one.

  Searches for an existing GL account with the same name and type.
  If found, returns it. Otherwise, creates a new one.

  ## Parameters

    - `name` - The GL account name
    - `type` - The account type (asset, liability, etc.)
    - `sub_type` - The account sub-type (bank, credit_card, etc.)
    - `tenant_id` - The tenant UUID
    - `opts` - Options (currently unused but reserved for future use)

  ## Returns

    - `{:ok, account}` - The found or created GL account
    - `{:error, reason}` - On failure
  """
  def find_or_create_gl_account(name, type, sub_type, tenant_id, opts \\ []) do
    # The GL is a side effect of linking a bank account, including for banking-only writers.
    with {:ok, bank_opts} <- bank_write_options(tenant_id, opts) do
      gl_opts = Keyword.put(bank_opts, :authorize?, false)
      do_find_or_create_gl_account(name, type, sub_type, tenant_id, gl_opts)
    end
  end

  defp bank_write_options(tenant_id, opts) do
    case Keyword.fetch(opts, :actor) do
      {:ok, actor} ->
        if Permissions.permitted_in_tenant?(actor, tenant_id, "banking:write"),
          do: {:ok, [tenant: tenant_id, actor: actor, authorize?: true]},
          else: {:error, :forbidden}

      :error ->
        {:ok, [tenant: tenant_id, authorize?: false]}
    end
  end

  defp do_find_or_create_gl_account(name, type, sub_type, tenant_id, opts) do
    case find_gl_account_by_name_and_type(name, type, opts) do
      {:ok, existing} ->
        Logger.debug("Found existing GL account",
          gl_account_id: existing.id,
          name: name
        )

        {:ok, existing}

      :not_found ->
        create_gl_account(name, type, sub_type, tenant_id, opts)

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Composes a descriptive GL account name from bank account details.

  ## Examples

      iex> compose_gl_account_name("Chase", "Business Checking", "checking", "1234")
      "Chase - Business Checking"

      iex> compose_gl_account_name("Chase", "1234", "checking", "1234")
      "Chase - Checking"

      iex> compose_gl_account_name(nil, nil, "credit_card", "5678")
      "Credit Card - 5678"
  """
  def compose_gl_account_name(institution, account_name, account_type, mask) do
    # Normalize inputs
    institution = normalize_string(institution)
    account_name = normalize_string(account_name)
    mask = normalize_string(mask)

    cond do
      # If we have both institution and a real account name (not just last4)
      institution && account_name && account_name != mask ->
        "#{institution} - #{account_name}"

      # If we have institution but name is just the last4
      institution && mask ->
        type_name = humanize_account_type(account_type)
        "#{institution} - #{type_name}"

      # If we have institution only
      institution ->
        type_name = humanize_account_type(account_type)
        "#{institution} - #{type_name}"

      # Fallback with mask
      mask ->
        type_name = humanize_account_type(account_type)
        "#{type_name} - #{mask}"

      # Ultimate fallback
      true ->
        humanize_account_type(account_type)
    end
  end

  # Private functions

  defp find_gl_account_by_name_and_type(name, type, opts) do
    query =
      Account
      |> Ash.Query.filter(name == ^name and type == ^type and active == true)

    case Ash.read_one(query, opts) do
      {:ok, nil} -> :not_found
      {:ok, account} -> {:ok, account}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_gl_account(name, type, sub_type, tenant_id, opts) do
    attrs = %{
      tenant_id: tenant_id,
      source_system: "bank_feed",
      source_id: "bank_feed_#{:erlang.unique_integer([:positive])}",
      name: name,
      type: type,
      sub_type: sub_type,
      active: true,
      description: "Auto-created from linked bank account"
    }

    case Ledger.create_canonical_account(attrs, opts) do
      {:ok, account} ->
        Logger.info("Created new GL account for bank feed",
          gl_account_id: account.id,
          name: name,
          code: account.code
        )

        {:ok, account}

      {:error, reason} = error ->
        Logger.error("Failed to create GL account",
          name: name,
          reason: inspect(reason)
        )

        error
    end
  end

  defp normalize_string(nil), do: nil
  defp normalize_string(""), do: nil
  defp normalize_string(s) when is_binary(s), do: String.trim(s)

  defp humanize_account_type("checking"), do: "Checking"
  defp humanize_account_type("savings"), do: "Savings"
  defp humanize_account_type("money_market"), do: "Money Market"
  defp humanize_account_type("credit_card"), do: "Credit Card"
  defp humanize_account_type("line_of_credit"), do: "Line of Credit"
  defp humanize_account_type("loan"), do: "Loan"
  defp humanize_account_type(_), do: "Bank Account"
end
