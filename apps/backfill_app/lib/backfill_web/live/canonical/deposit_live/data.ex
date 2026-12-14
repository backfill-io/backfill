# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.DepositLive.Data do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]
  use BackfillWeb, :verified_routes
  require Ash.Query
  alias Ash.Query
  alias Backfill.Documents.ListPage
  alias Backfill.Domains.Banking
  alias Backfill.Finance.CashList
  alias Backfill.Finance.DirectoryList
  alias BackfillWeb.Canonical.DepositLive.Views
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.ListPage.Pagination
  import BackfillWeb.Helpers.Formatting, only: [truncate_id: 1]

  # ============================================================================
  # Data Loading
  # ============================================================================

  def build_export_query(socket) do
    Pagination.query(socket, :deposits, &CashList.deposits/4)
  end

  def load_deposits(socket) do
    tenant = socket.assigns.tenant

    Pagination.load(
      socket,
      build_export_query(socket),
      [deposits: [], grouped_deposits: nil, accounts: %{}],
      fn socket, deposits ->
        # Load account names for display
        accounts = load_accounts_for_deposits(deposits, tenant.id, socket.assigns[:actor])

        grouped =
          if socket.assigns.group_by,
            do: group_deposits(deposits, socket.assigns.group_by, accounts)

        socket
        |> assign(:deposits, deposits)
        |> assign(:grouped_deposits, grouped)
        |> assign(:accounts, accounts)
      end
    )
  end

  defp load_accounts_for_deposits(deposits, tenant_id, actor) do
    account_ids =
      deposits
      |> Enum.map(& &1.deposit_to_account_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if account_ids == [] do
      %{}
    else
      case Backfill.Resources.Finance.Account
           |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
           |> Query.filter(id in ^account_ids)
           |> Ash.read() do
        {:ok, accounts} -> Map.new(accounts, &{&1.id, &1})
        _ -> %{}
      end
    end
  end

  defp load_accounts_by_ids([], _tenant_id, _actor), do: %{}

  defp load_accounts_by_ids(account_ids, tenant_id, actor) do
    case Backfill.Resources.Finance.Account
         |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
         |> Query.filter(id in ^account_ids)
         |> Ash.read() do
      {:ok, accounts} -> Map.new(accounts, &{&1.id, &1})
      _ -> %{}
    end
  end

  def load_account_options(socket) do
    options =
      AccountOptions.cash_account_options(socket.assigns.tenant.id, socket.assigns[:actor])

    assign(socket, :account_options, options)
  end

  def load_deposit_line_accounts(socket) do
    tenant = socket.assigns.tenant

    options =
      case Ash.read(DirectoryList.active_accounts_query(tenant.id, socket.assigns.actor)) do
        {:ok, accounts} -> AccountOptions.hierarchical_account_options(accounts)
        {:error, _} -> []
      end

    assign(socket, :deposit_line_account_options, options)
  end

  defp group_deposits(deposits, "status", _accounts) do
    Enum.group_by(deposits, & &1.status)
  end

  defp group_deposits(deposits, "deposit_to_account_id", accounts) do
    Enum.group_by(deposits, fn d -> Views.get_account_name(d.deposit_to_account_id, accounts) end)
  end

  defp group_deposits(deposits, "month", _accounts),
    do: ListPage.group_by_month(deposits, & &1.deposit_date)

  defp group_deposits(deposits, _, _accounts), do: %{"All" => deposits}

  def load_deposit_detail(socket, deposit_id) do
    tenant = socket.assigns.tenant
    actor = socket.assigns.actor

    with {:ok, deposit} <-
           Banking.get_canonical_deposit(deposit_id, tenant: tenant.id, actor: actor),
         {:ok, detail} <- DocumentDetail.load(deposit.id, tenant.id, actor: actor) do
      deposit_lines = detail.payload["lines"] || detail.payload["line_items"] || []

      # Make sure accounts map includes the deposit account and line accounts
      line_account_ids =
        deposit_lines
        |> Enum.map(& &1["account_id"])
        |> Enum.reject(&is_nil/1)

      all_needed_ids =
        ([deposit.deposit_to_account_id] ++ line_account_ids)
        |> Enum.reject(&(is_nil(&1) or Map.has_key?(socket.assigns.accounts, &1)))

      accounts =
        if all_needed_ids != [] do
          load_accounts_by_ids(all_needed_ids, tenant.id, actor)
          |> Map.merge(socket.assigns.accounts)
        else
          socket.assigns.accounts
        end

      socket
      |> DocumentDetail.assign_detail(detail, :selected_deposit, deposit)
      |> assign(:page_title, "Deposit • #{deposit.document_number || truncate_id(deposit.id)}")
      |> assign(:deposit_lines, deposit_lines)
      |> assign(:accounts, accounts)
      |> assign(
        :deposit_detail_calculation,
        DocumentTotalsSource.persisted_calculation(detail.payload)
      )
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Deposits")
        |> assign(:selected_deposit, nil)
        |> assign(:versions, [])
        |> assign(:journal_entries, [])
        |> assign(:related_documents, [])
        |> assign(:activity_timeline, [])
        |> assign(:deposit_lines, [])
        |> assign(:deposit_detail_calculation, nil)
    end
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
end
