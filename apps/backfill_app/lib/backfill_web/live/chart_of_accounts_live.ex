# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ChartOfAccountsLive do
  @moduledoc """
  Chart of Accounts management UI.

  Features:
  - Browse and filter accounts (type, source, slot status)
  - Inline slot assignment via dropdown
  - Add/Edit account modals
  - Apply COA templates
  - Import from destination (QBO)
  - Missing required slots warning
  """
  use BackfillWeb, :live_view

  alias Backfill.COA.SlotSuggester
  alias Backfill.COA.Templates
  alias Backfill.Domains.Platform
  alias Backfill.Finance.DirectoryList
  alias Backfill.Finance.ListFilterSpec
  alias Backfill.Ledger.BalanceAdjustment
  alias Backfill.Policies.Config
  alias Backfill.Resources.Finance.Account
  alias BackfillWeb.Components.FilterPanel
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Helpers.AccountOptions

  require Ash.Query
  require Logger

  import BackfillWeb.Components.Modal

  # Display "Income" instead of "Revenue" to match common accounting terminology
  defp format_type_label("revenue"), do: "Income"
  defp format_type_label(type) when is_binary(type), do: String.capitalize(type)
  defp format_type_label(nil), do: "Unknown"

  # Format sub_type with underscores converted to spaces and title case
  defp format_sub_type_label(sub_type) when is_binary(sub_type) do
    sub_type
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp format_sub_type_label(nil), do: "None"

  defp account_display_name(%{code: code, name: name}) when is_binary(code) and code != "",
    do: "#{code} - #{name}"

  defp account_display_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp account_display_name(%{id: id}) when is_binary(id), do: String.slice(id, 0, 8)
  defp account_display_name(_account), do: "Account"

  @account_type_groups [
    {"asset", "Asset",
     [
       {"bank", "Bank"},
       {"accounts_receivable", "Accounts Receivable"},
       {"other_current_asset", "Other Current Asset"},
       {"fixed", "Fixed Asset"},
       {"other_asset", "Other Asset"}
     ]},
    {"liability", "Liability",
     [
       {"accounts_payable", "Accounts Payable"},
       {"credit_card", "Credit Card"},
       {"other_current_liability", "Other Current Liability"},
       {"long_term", "Long-term Liability"}
     ]},
    {"equity", "Equity",
     [
       {"owner_equity", "Owner's Equity"},
       {"retained_earnings", "Retained Earnings"},
       {"opening_balance", "Opening Balance Equity"}
     ]},
    {"revenue", "Income",
     [
       {"income", "Income"},
       {"other_income", "Other Income"}
     ]},
    {"expense", "Expense",
     [
       {"expense", "Expense"},
       {"cogs", "Cost of Goods Sold"},
       {"other_expense", "Other Expense"}
     ]}
  ]

  @sub_type_to_type for {type, _, options} <- @account_type_groups,
                        {key, _} <- options,
                        into: %{},
                        do: {key, type}
  @grouped_sub_types Enum.map(@account_type_groups, fn {_, label, options} ->
                       {label, Enum.map(options, fn {id, name} -> %{id: id, name: name} end)}
                     end)

  defp type_for_sub_type(sub_type), do: Map.get(@sub_type_to_type, sub_type)
  defp grouped_sub_types_for_select, do: @grouped_sub_types

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns.selected_tenant

    socket =
      socket
      |> assign(:page_title, "Chart of Accounts")
      |> assign(:tenant, tenant)
      |> assign(:current_page, :chart_of_accounts)
      |> assign(:account_filters, ListFilterSpec.from_saved(:accounts, %{}))
      |> assign(:sort_by, :code)
      |> assign(:sort_order, :asc)
      # Detail pane state
      |> assign(:editing_account, nil)
      |> assign(:panel_mode, nil)
      |> assign(:detail_expanded, false)
      |> assign(:parent_account_groups, [])
      |> assign(:selected_parent_id, nil)
      |> assign(:form_params, %{})
      # Modals that stay as modals
      |> assign(:show_template_modal, false)
      |> assign(:selected_template, nil)
      |> assign(:confirm_deactivate_account, nil)
      |> assign(:templates, Templates.list_templates())
      |> assign(:accounts, [])
      |> assign(:account_tree, [])
      |> assign(:account_types, [])
      |> assign(:account_sources, [])
      |> assign(:account_sub_types, [])
      |> assign(:slot_coverage, %{assigned: 0, total: 0, missing: [], assigned_slots: []})
      |> assign(:slot_descriptions, %{})

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = ListFilterSpec.url_params(:accounts, params)

    socket =
      socket
      |> assign(:account_filters, ListFilterSpec.from_saved(:accounts, filters))
      |> assign(:list_params, filters)
      |> assign(:list_path, ~p"/ledger/accounts?#{filters}")
      |> assign(:new_path, ~p"/ledger/accounts/new?#{filters}")

    socket =
      if connected?(socket) do
        socket
        |> load_accounts()
        |> load_slot_coverage()
        |> apply_action(socket.assigns.live_action, params)
      else
        socket
      end

    {:noreply, socket}
  end

  defp apply_action(socket, :new, params) do
    parent_groups = parent_account_groups(socket, nil)

    initial_form =
      if params["default_sub_type"],
        do: %{"sub_type" => params["default_sub_type"]},
        else: %{}

    socket
    |> assign(:panel_mode, :new)
    |> assign(:page_title, "New Account")
    |> assign(:editing_account, nil)
    |> assign(:parent_account_groups, parent_groups)
    |> assign(:selected_parent_id, nil)
    |> assign(:form_params, initial_form)
  end

  defp apply_action(socket, :edit, %{"id" => account_id}) do
    tenant_id = socket.assigns.tenant.id

    case Account
         |> Ash.Query.filter(id == ^account_id)
         |> Ash.Query.set_tenant(tenant_id)
         |> Ash.read_one() do
      {:ok, account} when not is_nil(account) ->
        parent_groups = parent_account_groups(socket, account.id)

        socket
        |> assign(:panel_mode, :edit)
        |> assign(:page_title, "Account • #{account_display_name(account)}")
        |> assign(:editing_account, account)
        |> assign(:parent_account_groups, parent_groups)
        |> assign(:selected_parent_id, account.parent_account_id)
        |> assign(:form_params, %{})

      _ ->
        socket
        |> assign(:panel_mode, nil)
        |> assign(:page_title, "Chart of Accounts")
        |> assign(:editing_account, nil)
        |> put_flash(:error, "Account not found")
    end
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:panel_mode, nil)
    |> assign(:page_title, "Chart of Accounts")
    |> assign(:editing_account, nil)
  end

  defp parent_account_groups(socket, exclude_id) do
    # A list filter must not restrict the choices in the form.
    accounts =
      if socket.assigns.list_params == %{} do
        socket.assigns.accounts
      else
        DirectoryList.active_accounts!(socket.assigns.tenant.id, socket.assigns[:actor])
      end

    AccountOptions.grouped_account_options(accounts, exclude_id: exclude_id)
  end

  @impl true
  def handle_event("filter_change", params, socket) do
    filter_params = ListFilterSpec.url_params(:accounts, params)

    {:noreply,
     push_patch(socket,
       to: ~p"/ledger/accounts?#{filter_params}"
     )}
  end

  @impl true
  def handle_event("clear_filters", _, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/ledger/accounts"
     )}
  end

  @impl true
  def handle_event("assign_slot", %{"account_id" => account_id, "slot" => slot}, socket) do
    tenant_id = socket.assigns.tenant.id

    account =
      Account
      |> Ash.Query.filter(id == ^account_id)
      |> Ash.Query.set_tenant(tenant_id)
      |> Ash.read_one!()

    # Skip if slot hasn't changed (avoids phantom updates on LiveView reconnect)
    current_slot = account.slot || ""

    if current_slot == slot do
      {:noreply, socket}
    else
      actor = socket.assigns[:actor]

      result =
        if slot == "" do
          account
          |> Ash.Changeset.for_update(:clear_slot, %{}, actor: actor)
          |> Ash.update(tenant: tenant_id)
        else
          account
          |> Ash.Changeset.for_update(:assign_slot, %{slot: slot}, actor: actor)
          |> Ash.update(tenant: tenant_id)
        end

      case result do
        {:ok, _} ->
          socket =
            socket
            |> load_accounts()
            |> load_slot_coverage()
            |> put_flash(:success, "Slot updated successfully")

          {:noreply, socket}

        {:error, %Ash.Error.Invalid{} = error} ->
          message =
            error
            |> Map.get(:errors, [])
            |> Enum.map_join(", ", & &1.message)

          {:noreply, put_flash(socket, :error, "Slot #{message}")}

        {:error, error} ->
          {:noreply, put_flash(socket, :error, "Failed to update slot: #{inspect(error)}")}
      end
    end
  end

  @impl true
  def handle_event("toggle_active", %{"account_id" => account_id}, socket) do
    tenant_id = socket.assigns.tenant.id

    account =
      Account
      |> Ash.Query.filter(id == ^account_id)
      |> Ash.Query.set_tenant(tenant_id)
      |> Ash.read_one!()

    # Warn if trying to deactivate an account with a slot assigned
    if account.active && account.slot do
      {:noreply, assign(socket, :confirm_deactivate_account, account)}
    else
      do_toggle_active(socket, account, tenant_id)
    end
  end

  @impl true
  def handle_event("confirm_deactivate", _, socket) do
    account = socket.assigns.confirm_deactivate_account
    tenant_id = socket.assigns.tenant.id

    socket = assign(socket, :confirm_deactivate_account, nil)
    do_toggle_active(socket, account, tenant_id)
  end

  @impl true
  def handle_event("cancel_deactivate", _, socket) do
    {:noreply, assign(socket, :confirm_deactivate_account, nil)}
  end

  @impl true
  def handle_event("show_add_form", _, socket) do
    {:noreply, push_patch(socket, to: socket.assigns.new_path)}
  end

  @impl true
  def handle_event("close_detail", _, socket) do
    {:noreply, push_patch(socket, to: socket.assigns.list_path)}
  end

  @impl true
  def handle_event("toggle_detail_expand", _params, socket) do
    {:noreply, assign(socket, :detail_expanded, !socket.assigns.detail_expanded)}
  end

  @impl true
  def handle_event("show_template_modal", _, socket) do
    {:noreply, socket |> assign(:show_template_modal, true) |> assign(:selected_template, nil)}
  end

  @impl true
  def handle_event("close_template_modal", _, socket) do
    {:noreply, socket |> assign(:show_template_modal, false) |> assign(:selected_template, nil)}
  end

  @impl true
  def handle_event("select_template", %{"template" => key}, socket) do
    template = Enum.find(socket.assigns.templates, &(&1.key == key))
    {:noreply, assign(socket, :selected_template, template)}
  end

  @impl true
  def handle_event("back_to_templates", _, socket) do
    {:noreply, assign(socket, :selected_template, nil)}
  end

  @impl true
  def handle_event("apply_template", %{"template" => template_key}, socket) do
    tenant = socket.assigns.tenant

    case Templates.apply_template(tenant.id, template_key) do
      {:ok, created} ->
        # Mark the template as applied on the tenant so the button hides
        template_atom = String.to_existing_atom(template_key)

        {:ok, updated_tenant} =
          Platform.update_tenant(tenant, %{coa_template: template_atom},
            actor: socket.assigns[:actor]
          )

        socket =
          socket
          |> assign(:tenant, updated_tenant)
          |> assign(:show_template_modal, false)
          |> load_accounts()
          |> load_slot_coverage()
          |> put_flash(:success, "Starter pack applied. Created #{length(created)} accounts.")

        {:noreply, socket}

      {:error, :template_not_found} ->
        {:noreply, put_flash(socket, :error, "Starter pack not found")}

      {:error, {:partial_failure, errors}} ->
        error_details =
          errors
          |> Enum.take(3)
          |> Enum.map_join("; ", fn {:error, err} -> inspect(err, pretty: true, limit: 200) end)

        Logger.error("Template application failed: #{inspect(errors)}")

        {:noreply, put_flash(socket, :error, "Some accounts failed to create: #{error_details}")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, "Failed to apply starter pack: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("validate_account", %{"account" => params}, socket) do
    {:noreply, assign(socket, :form_params, params)}
  end

  @impl true
  def handle_event("create_account", %{"account" => params}, socket) do
    tenant_id = socket.assigns.tenant.id

    # Derive type from sub_type (combined dropdown)
    sub_type = if(params["sub_type"] == "", do: nil, else: params["sub_type"])
    type = if(sub_type, do: type_for_sub_type(sub_type), else: nil)

    attrs = %{
      tenant_id: tenant_id,
      source_system: "manual",
      source_id: Ash.UUID.generate(),
      # Normalize empty string to nil so GenerateAccountCode triggers auto-generation
      code: if(params["code"] == "", do: nil, else: params["code"]),
      name: params["name"],
      type: type,
      sub_type: sub_type,
      parent_account_id:
        if(params["parent_account_id"] == "", do: nil, else: params["parent_account_id"]),
      slot: if(params["slot"] == "", do: nil, else: params["slot"]),
      description: params["description"],
      active: true
    }

    case Account
         |> Ash.Changeset.for_create(:ingest, attrs, actor: socket.assigns[:actor])
         |> Ash.create(tenant: tenant_id) do
      {:ok, created_account} ->
        {flash_kind, flash_msg} =
          maybe_create_opening_balance(
            socket.assigns.tenant,
            created_account,
            params,
            socket.assigns[:actor]
          )

        base_msg =
          "Account \"#{created_account.name}\" (#{created_account.code}) created successfully"

        socket =
          socket
          |> load_accounts()
          |> load_slot_coverage()
          |> put_flash(flash_kind, if(flash_msg, do: "#{base_msg}. #{flash_msg}", else: base_msg))
          |> push_patch(to: socket.assigns.list_path)

        {:noreply, socket}

      {:error, %Ash.Error.Invalid{} = error} ->
        message =
          error
          |> Map.get(:errors, [])
          |> Enum.map_join(", ", & &1.message)

        {:noreply, put_flash(socket, :error, "Failed to create account: #{message}")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, "Failed to create account: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("edit_account", %{"id" => account_id}, socket) do
    {:noreply,
     push_patch(socket, to: ~p"/ledger/accounts/#{account_id}/edit?#{socket.assigns.list_params}")}
  end

  @impl true
  def handle_event("update_account", %{"account" => params}, socket) do
    tenant_id = socket.assigns.tenant.id
    account = socket.assigns.editing_account

    # Derive type from sub_type (combined dropdown)
    sub_type = if(params["sub_type"] == "", do: nil, else: params["sub_type"])
    type = if(sub_type, do: type_for_sub_type(sub_type), else: nil)

    attrs = %{
      code: params["code"],
      name: params["name"],
      type: type,
      sub_type: sub_type,
      parent_account_id:
        if(params["parent_account_id"] == "", do: nil, else: params["parent_account_id"]),
      slot: if(params["slot"] == "", do: nil, else: params["slot"]),
      description: params["description"]
    }

    case account
         |> Ash.Changeset.for_update(:update, attrs, actor: socket.assigns[:actor])
         |> Ash.update(tenant: tenant_id) do
      {:ok, updated_account} ->
        socket =
          socket
          |> load_accounts()
          |> load_slot_coverage()
          |> put_flash(:success, "Account \"#{updated_account.name}\" updated successfully")
          |> push_patch(to: socket.assigns.list_path)

        {:noreply, socket}

      {:error, %Ash.Error.Invalid{} = error} ->
        message =
          error
          |> Map.get(:errors, [])
          |> Enum.map_join(", ", & &1.message)

        {:noreply, put_flash(socket, :error, "Failed to update account: #{message}")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, "Failed to update account: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("auto_suggest_slots", _, socket) do
    tenant_id = socket.assigns.tenant.id
    accounts = socket.assigns.accounts

    # Get accounts without slots and suggest them
    accounts_without_slots = Enum.filter(accounts, &is_nil(&1.slot))
    suggestions = SlotSuggester.suggest_slots_bulk(accounts_without_slots)

    actor = socket.assigns[:actor]

    # Apply high-confidence suggestions
    applied_count =
      accounts_without_slots
      |> Enum.filter(fn account ->
        case Map.get(suggestions, account.id) do
          %{confidence: :high} -> true
          _ -> false
        end
      end)
      |> Enum.reduce(0, fn account, count ->
        suggestion = Map.get(suggestions, account.id)

        result =
          account
          |> Ash.Changeset.for_update(:assign_slot, %{slot: suggestion.slot}, actor: actor)
          |> Ash.update(tenant: tenant_id)

        case result do
          {:ok, _} -> count + 1
          {:error, _} -> count
        end
      end)

    socket =
      socket
      |> load_accounts()
      |> load_slot_coverage()
      |> put_flash(:success, "Auto-assigned #{applied_count} slots based on account names")

    {:noreply, socket}
  end

  @impl true
  def handle_event("sort", %{"field" => field}, socket) do
    field_atom = String.to_existing_atom(field)

    {sort_by, sort_order} =
      if socket.assigns.sort_by == field_atom do
        {field_atom, if(socket.assigns.sort_order == :asc, do: :desc, else: :asc)}
      else
        {field_atom, :asc}
      end

    {:noreply,
     socket
     |> assign(:sort_by, sort_by)
     |> assign(:sort_order, sort_order)
     |> load_accounts()}
  end

  @impl true
  def handle_info({"parent_account_selected", %{id: id}}, socket) do
    parent_id = if id == "", do: nil, else: id
    {:noreply, assign(socket, :selected_parent_id, parent_id)}
  end

  @impl true
  def handle_info({"sub_type_selected", %{id: id}}, socket) do
    form_params = Map.put(socket.assigns.form_params, "sub_type", id)
    {:noreply, assign(socket, :form_params, form_params)}
  end

  # Private functions

  defp do_toggle_active(socket, account, tenant_id) do
    result =
      account
      |> Ash.Changeset.for_update(:update, %{active: not account.active},
        actor: socket.assigns[:actor]
      )
      |> Ash.update(tenant: tenant_id)

    case result do
      {:ok, _} ->
        socket =
          socket
          |> load_accounts()
          |> load_slot_coverage()
          |> put_flash(
            :info,
            if(account.active, do: "Account deactivated", else: "Account activated")
          )

        # Re-patch to refresh the editing pane if it's open for this account
        socket =
          if socket.assigns.panel_mode == :edit &&
               socket.assigns.editing_account &&
               socket.assigns.editing_account.id == account.id do
            push_patch(socket,
              to: ~p"/ledger/accounts/#{account.id}/edit?#{socket.assigns.list_params}"
            )
          else
            socket
          end

        {:noreply, socket}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, "Failed to update account: #{inspect(error)}")}
    end
  end

  defp load_accounts(socket) do
    tenant_id = socket.assigns.tenant.id

    sort_by = socket.assigns.sort_by
    sort_order = socket.assigns.sort_order

    {accounts, all_accounts} =
      DirectoryList.chart_of_accounts(
        tenant_id,
        socket.assigns[:actor],
        socket.assigns.account_filters,
        {sort_by, sort_order}
      )

    {type_set, source_set, sub_type_set} =
      Enum.reduce(all_accounts, {MapSet.new(), MapSet.new(), MapSet.new()}, fn account,
                                                                               {types_acc,
                                                                                sources_acc,
                                                                                sub_types_acc} ->
        sub_types_acc =
          if account.sub_type,
            do: MapSet.put(sub_types_acc, account.sub_type),
            else: sub_types_acc

        {
          MapSet.put(types_acc, account.type),
          MapSet.put(sources_acc, account.source_system),
          sub_types_acc
        }
      end)

    types = type_set |> MapSet.to_list() |> Enum.sort()
    sources = source_set |> MapSet.to_list() |> Enum.sort()
    sub_types = sub_type_set |> MapSet.to_list() |> Enum.sort()

    # Build hierarchical tree for display
    account_tree = build_account_tree(accounts, sort_by, sort_order)

    socket
    |> assign(:accounts, accounts)
    |> assign(:account_tree, account_tree)
    |> assign(:account_types, types)
    |> assign(:account_sources, sources)
    |> assign(:account_sub_types, sub_types)
  end

  # Build hierarchical account list with depth for indentation
  # Returns list of {account, depth} tuples in display order
  defp sort_indicator(assigns) do
    ~H"""
    <%= if @sort_by == @field do %>
      <.icon
        name={if @sort_order == :asc, do: "hero-chevron-up", else: "hero-chevron-down"}
        class="size-3"
      />
    <% else %>
      <.icon name="hero-chevron-up-down" class="size-3 opacity-30" />
    <% end %>
    """
  end

  defp build_account_tree(accounts, sort_by, sort_order) do
    # Build lookup maps
    by_id = Map.new(accounts, &{&1.id, &1})
    children_map = Enum.group_by(accounts, & &1.parent_account_id)
    sort_fn = &sort_accounts(&1, sort_by, sort_order)

    # Find root accounts (no parent or parent not in current list)
    roots =
      accounts
      |> Enum.filter(fn acc ->
        is_nil(acc.parent_account_id) || !Map.has_key?(by_id, acc.parent_account_id)
      end)
      |> sort_fn.()

    # Recursively flatten with depth
    flatten_tree(roots, children_map, sort_fn, 0, [])
    |> Enum.reverse()
  end

  defp sort_accounts(accounts, field, :asc) do
    Enum.sort_by(accounts, &(Map.get(&1, field) || ""))
  end

  defp sort_accounts(accounts, field, :desc) do
    Enum.sort_by(accounts, &(Map.get(&1, field) || ""), :desc)
  end

  defp flatten_tree([], _children_map, _sort_fn, _depth, acc), do: acc

  defp flatten_tree([account | rest], children_map, sort_fn, depth, acc) do
    children =
      children_map
      |> Map.get(account.id, [])
      |> sort_fn.()

    # Add current account, then recurse into children, then continue with siblings
    acc = [{account, depth} | acc]
    acc = flatten_tree(children, children_map, sort_fn, depth + 1, acc)
    flatten_tree(rest, children_map, sort_fn, depth, acc)
  end

  defp has_children?(account, accounts) do
    Enum.any?(accounts, &(&1.parent_account_id == account.id))
  end

  defp load_slot_coverage(socket) do
    tenant_id = socket.assigns.tenant.id
    coverage = Config.check_slot_coverage(tenant_id)
    slot_descriptions = Config.slot_descriptions()

    socket
    |> assign(:slot_coverage, coverage)
    |> assign(:slot_descriptions, slot_descriptions)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full flex flex-col bg-base-200">
      <div id="assistant-page-context" phx-hook="AssistantContext" data-assistant-context data-type="account" data-id={@editing_account && @editing_account.id || ""}></div>
      <%!-- Header --%>
      <div class="border-b border-neutral bg-base-100 px-4 py-4 sm:px-6">
        <div class="flex flex-col gap-4 sm:flex-row sm:items-center sm:justify-between">
          <div class="min-w-0">
            <h1 class="text-xl font-semibold text-base-content">Chart of Accounts</h1>
            <p class="text-sm text-base-content/60 mt-1">
              {length(@accounts)} accounts • {@slot_coverage.assigned} slots assigned
            </p>
          </div>
          <div class="flex w-full gap-2 overflow-x-auto pb-1 sm:w-auto sm:flex-wrap sm:justify-end sm:overflow-visible sm:pb-0">
            <button
              phx-click="auto_suggest_slots"
              class="btn btn-ghost btn-sm shrink-0 whitespace-nowrap"
            >
              <.icon name="hero-sparkles" class="size-4" /> Auto-assign Slots
            </button>
            <%= if is_nil(@tenant.coa_template) do %>
              <button
                phx-click="show_template_modal"
                class="btn btn-ghost btn-sm shrink-0 whitespace-nowrap"
              >
                <.icon name="hero-document-duplicate" class="size-4" /> Starter Pack
              </button>
            <% end %>
            <.link
              patch={@new_path}
              class="btn btn-primary btn-sm shrink-0 whitespace-nowrap"
            >
              <.icon name="hero-plus" class="size-4" /> New Account
            </.link>
          </div>
        </div>
      </div>

      <%!-- Filters --%>
      <FilterPanel.filter_panel id="chart-of-accounts-filters">
        <.form
          for={%{}}
          phx-change="filter_change"
          class="flex flex-col gap-3 md:flex-row md:flex-wrap md:items-end md:gap-4"
        >
          <div class="w-full md:w-auto md:flex-1 md:min-w-[200px] md:max-w-[300px]">
            <label class="block text-xs font-medium text-base-content/60 mb-1">Search</label>
            <input
              type="text"
              name="search"
              value={@account_filters.search || ""}
              placeholder="Name, code, source ID or parent..."
              class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
            />
          </div>
          <.styled_select
            name="type"
            value={@account_filters.type || ""}
            label="Type"
            options={[{"All Types", ""} | Enum.map(@account_types, &{format_type_label(&1), &1})]}
            wrapper_class="w-full md:flex-1 md:min-w-[120px] md:max-w-[150px]"
          />
          <.styled_select
            name="source"
            value={@account_filters.source || ""}
            label="Source"
            options={[{"All Sources", ""} | Enum.map(@account_sources, &{&1, &1})]}
            wrapper_class="w-full md:flex-1 md:min-w-[120px] md:max-w-[150px]"
          />
          <.styled_select
            name="active"
            value={@account_filters.active || ""}
            label="Active"
            options={[{"All", ""}, {"Active", "true"}, {"Inactive", "false"}]}
            wrapper_class="w-full md:flex-1 md:min-w-[120px] md:max-w-[150px]"
          />
          <.styled_select
            name="slot_filter"
            value={@account_filters.slot || ""}
            label="Slot Status"
            options={[{"All", ""}, {"Has Slot", "assigned"}, {"No Slot", "unassigned"}]}
            wrapper_class="w-full md:flex-1 md:min-w-[120px] md:max-w-[150px]"
          />
          <%= if length(@account_sub_types) > 0 do %>
            <.styled_select
              name="sub_type"
              value={@account_filters.sub_type || ""}
              label="Sub-type"
              options={[{"All Sub-types", ""} | Enum.map(@account_sub_types, &{format_sub_type_label(&1), &1})]}
              wrapper_class="w-full md:flex-1 md:min-w-[140px] md:max-w-[180px]"
            />
          <% end %>
          <button
            type="button"
            phx-click="clear_filters"
            class="self-start px-3 py-2 text-sm text-base-content/70 hover:text-base-content md:self-auto"
          >
            Clear
          </button>
        </.form>
      </FilterPanel.filter_panel>

      <%!-- Content: Table + Detail --%>
      <div class="flex-1 flex overflow-hidden relative">
        <%!-- Table --%>
        <div class={[
          "flex-1 flex flex-col overflow-hidden w-full",
          @panel_mode && "lg:w-1/2"
        ]}>
          <div class="flex-1 overflow-auto">
            <%= if length(@accounts) == 0 do %>
              <div class="flex flex-col items-center justify-center h-full text-base-content/50">
                <.icon name="hero-banknotes" class="size-12 mb-3 opacity-50" />
                <p class="text-sm">No accounts found</p>
                <button
                  phx-click="show_template_modal"
                  class="btn btn-primary btn-sm mt-4"
                >
                  Apply a starter pack to get started
                </button>
              </div>
            <% else %>
              <table class="min-w-[920px] w-full">
                <thead class="sticky top-0 bg-base-200 z-10">
                  <tr class="text-left text-xs font-medium text-base-content/60 uppercase">
                    <th class="px-6 py-3 cursor-pointer hover:text-base-content select-none" phx-click="sort" phx-value-field="code">
                      <div class="flex items-center gap-1">
                        Code
                        <.sort_indicator field={:code} sort_by={@sort_by} sort_order={@sort_order} />
                      </div>
                    </th>
                    <th class="px-6 py-3 cursor-pointer hover:text-base-content select-none" phx-click="sort" phx-value-field="name">
                      <div class="flex items-center gap-1">
                        Name
                        <.sort_indicator field={:name} sort_by={@sort_by} sort_order={@sort_order} />
                      </div>
                    </th>
                    <th class="px-6 py-3 cursor-pointer hover:text-base-content select-none" phx-click="sort" phx-value-field="type">
                      <div class="flex items-center gap-1">
                        Type
                        <.sort_indicator field={:type} sort_by={@sort_by} sort_order={@sort_order} />
                      </div>
                    </th>
                    <th class="px-6 py-3 cursor-pointer hover:text-base-content select-none" phx-click="sort" phx-value-field="source_system">
                      <div class="flex items-center gap-1">
                        Source
                        <.sort_indicator field={:source_system} sort_by={@sort_by} sort_order={@sort_order} />
                      </div>
                    </th>
                    <th class="px-6 py-3 cursor-pointer hover:text-base-content select-none" phx-click="sort" phx-value-field="slot">
                      <div class="flex items-center gap-1">
                        Slot
                        <.sort_indicator field={:slot} sort_by={@sort_by} sort_order={@sort_order} />
                      </div>
                    </th>
                    <th class="px-6 py-3 cursor-pointer hover:text-base-content select-none" phx-click="sort" phx-value-field="active">
                      <div class="flex items-center gap-1">
                        Status
                        <.sort_indicator field={:active} sort_by={@sort_by} sort_order={@sort_order} />
                      </div>
                    </th>
                    <th class="px-6 py-3"></th>
                  </tr>
                </thead>
                <tbody class="bg-base-100">
                  <%= for {account, depth} <- @account_tree do %>
                    <.account_row
                      account={account}
                      depth={depth}
                      has_children={has_children?(account, @accounts)}
                      slot_descriptions={@slot_descriptions}
                      tenant_id={@tenant.id}
                    />
                  <% end %>
                </tbody>
              </table>
            <% end %>
          </div>

          <%!-- Slot Coverage Section --%>
          <.slot_coverage_card coverage={@slot_coverage} slot_descriptions={@slot_descriptions} />
        </div>

        <%!-- Account Form (right pane) --%>
        <%= if @panel_mode do %>
          <DetailPane.detail_pane
            id="account-detail-pane"
            title={if @panel_mode == :edit && @editing_account, do: @editing_account.name, else: "New Account"}
            breadcrumbs={[{"Chart of Accounts", @list_path}]}
            expanded={@detail_expanded}
            on_toggle_expand="toggle_detail_expand"
          >
            <%= if @panel_mode == :edit && @editing_account do %>
              <.account_detail_header account={@editing_account} />
            <% end %>
            <.account_form
              editing_account={@editing_account}
              parent_account_groups={@parent_account_groups}
              selected_parent_id={@selected_parent_id}
              slot_descriptions={@slot_descriptions}
              grouped_sub_types_for_select={grouped_sub_types_for_select()}
              panel_mode={@panel_mode}
              form_params={@form_params}
            />
            <:footer>
              <DetailPaneFooter.detail_pane_footer
                form_id="account-form"
                cancel_path={@list_path}
                show_save={false}
                save_close_label={if @panel_mode == :edit, do: "Save Changes", else: "Create Account"}
              />
            </:footer>
          </DetailPane.detail_pane>
        <% end %>
      </div>

      <%!-- Template Modal: Step 2 - Preview --%>
      <.modal
        :if={@show_template_modal && @selected_template}
        title={@selected_template.name}
        on_close="close_template_modal"
        size="lg"
      >
        <div class="space-y-4">
          <p class="text-sm text-base-content/70">{@selected_template.highlights}</p>
          <div class="overflow-auto max-h-80 border border-neutral rounded-lg">
            <table class="w-full text-sm">
              <thead class="bg-base-200 sticky top-0">
                <tr class="text-left text-xs font-medium text-base-content/60 uppercase">
                  <th class="px-4 py-2">Code</th>
                  <th class="px-4 py-2">Name</th>
                  <th class="px-4 py-2">Type</th>
                  <th class="px-4 py-2">Slot</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-neutral">
                <tr :for={acct <- @selected_template.accounts} class="text-base-content/80">
                  <td class="px-4 py-2 font-mono text-xs">{acct.code}</td>
                  <td class="px-4 py-2">{acct.name}</td>
                  <td class="px-4 py-2 capitalize">{acct.type}</td>
                  <td class="px-4 py-2">
                    <span :if={acct.slot} class="badge badge-ghost badge-sm">{acct.slot}</span>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
        <:footer>
          <button phx-click="back_to_templates" class="btn btn-ghost btn-sm">Back</button>
          <button
            phx-click="apply_template"
            phx-value-template={@selected_template.key}
            class="btn btn-primary btn-sm"
          >
            Apply {to_string(@selected_template.account_count)} accounts
          </button>
        </:footer>
      </.modal>

      <%!-- Template Modal: Step 1 - Choose --%>
      <.modal
        :if={@show_template_modal && is_nil(@selected_template)}
        title="Apply Starter Pack"
        on_close="close_template_modal"
        size="lg"
      >
        <div class="space-y-4">
          <p class="text-sm text-base-content/70">
            Choose a starter pack to populate your chart of accounts. Existing accounts
            with the same code will be skipped.
          </p>
          <div class="space-y-3">
            <button
              :for={template <- @templates}
              phx-click="select_template"
              phx-value-template={template.key}
              class="w-full p-4 text-left border border-neutral rounded-lg hover:bg-base-200 transition-colors"
            >
              <div class="flex items-center justify-between gap-4">
                <div class="min-w-0">
                  <h3 class="font-medium text-base-content">{template.name}</h3>
                  <p class="text-sm text-base-content/60 mt-1">{template.description}</p>
                  <p class="text-xs text-base-content/40 mt-1">{template.highlights}</p>
                  <p class="text-xs text-base-content/50 mt-2">{template.account_count} accounts</p>
                </div>
                <.icon name="hero-chevron-right" class="size-5 shrink-0 text-base-content/30" />
              </div>
            </button>
          </div>
        </div>
        <:footer>
          <button phx-click="close_template_modal" class="btn btn-ghost btn-sm">Cancel</button>
        </:footer>
      </.modal>

      <%!-- Deactivate Confirmation Modal --%>
      <.confirm_dialog
        :if={@confirm_deactivate_account}
        title="Deactivate Account?"
        on_cancel="cancel_deactivate"
        on_confirm="confirm_deactivate"
        confirm_label="Deactivate Anyway"
        dangerous={true}
      >
        <p class="text-sm text-base-content/80 mb-4">
          <strong>{@confirm_deactivate_account.name}</strong>
          ({@confirm_deactivate_account.code}) has the
          <span class="font-mono px-1.5 py-0.5 bg-warning/10 text-warning rounded">
            {@confirm_deactivate_account.slot}
          </span>
          slot assigned.
        </p>
        <p class="text-sm text-warning/90 bg-warning/10 border border-warning/20 rounded-lg p-3">
          <strong>Warning:</strong>
          Deactivating this account will break policies that require the
          <span class="font-mono">{@confirm_deactivate_account.slot}</span>
          slot. You should assign another account to this slot first.
        </p>
      </.confirm_dialog>
    </div>
    """
  end

  # Components

  attr(:coverage, :map, required: true)
  attr(:slot_descriptions, :map, required: true)

  defp slot_coverage_card(assigns) do
    # Calculate overall slot coverage
    coverage_pct =
      if assigns.coverage.total > 0,
        do: div(assigns.coverage.assigned * 100, assigns.coverage.total),
        else: 0

    assigns =
      assigns
      |> assign(:coverage_pct, coverage_pct)
      |> assign(:has_any_slots, assigns.coverage.assigned > 0)

    ~H"""
    <div class="mx-4 my-4 rounded-lg border border-neutral bg-base-100 p-4 sm:mx-6 sm:my-6 sm:p-5">
      <%!-- Progress section --%>
      <div class="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between sm:gap-6">
        <%!-- Left: Progress bar and status --%>
        <div class="w-full sm:max-w-xs sm:flex-1">
          <div class="flex items-center gap-2 mb-2">
            <%= if @has_any_slots do %>
              <.icon name="hero-check-circle" class="size-5 text-success" />
              <span class="text-sm font-medium text-success">Slots Configured</span>
            <% else %>
              <.icon name="hero-information-circle" class="size-5 text-info" />
              <span class="text-sm font-medium text-info">No Slots Assigned Yet</span>
            <% end %>
          </div>

          <%!-- Progress bar --%>
          <div class="w-full bg-base-300 rounded-full h-2 mb-2">
            <div
              class={[
                "h-2 rounded-full transition-all duration-300",
                @has_any_slots && "bg-success",
                not @has_any_slots && "bg-info"
              ]}
              style={"width: #{@coverage_pct}%"}
            >
            </div>
          </div>

          <p class="text-xs text-base-content/60">
            {@coverage.assigned}/{@coverage.total} slots assigned
          </p>
        </div>

        <%!-- Right: Assigned slots grid --%>
        <%= if @has_any_slots do %>
          <div class="flex max-h-24 flex-wrap gap-1.5 overflow-y-auto pr-1 sm:max-h-32 sm:max-w-md">
            <%= for slot <- @coverage.assigned_slots do %>
              <% desc = Map.get(@slot_descriptions, slot, %{name: slot}) %>
              <div
                class="inline-flex items-center gap-1 rounded border border-success/30 bg-success/10 px-2 py-0.5 text-xs text-success"
                title={desc.name}
              >
                <.icon name="hero-check" class="size-3" />
                <span class="font-mono">{slot}</span>
              </div>
            <% end %>
          </div>
        <% end %>
      </div>

      <%!-- Collapsible explanation --%>
      <details class="mt-4 pt-4 border-t border-neutral group">
        <summary class="flex items-center gap-1.5 text-sm text-base-content/60 hover:text-base-content cursor-pointer list-none">
          <.icon name="hero-information-circle" class="size-4" />
          <span>What are slots?</span>
          <.icon
            name="hero-chevron-right"
            class="size-3 group-open:rotate-90"
          />
        </summary>
        <p class="mt-3 text-sm text-base-content/70 pl-5">
          Slots are semantic labels that tell Backfill which accounts to use for automated journal entries.
          For example, when recording a customer payment, Backfill needs to know which account is your
          "Accounts Receivable" (the <code class="text-xs bg-base-200 px-1 rounded">ar</code> slot) and
          which is your "Cash" account (the <code class="text-xs bg-base-200 px-1 rounded">cash</code> slot).
          The slots you need depend on your configured connectors and policies.
        </p>
      </details>
    </div>
    """
  end

  attr(:account, :map, required: true)
  attr(:depth, :integer, default: 0)
  attr(:has_children, :boolean, default: false)
  attr(:slot_descriptions, :map, required: true)
  attr(:tenant_id, :string, required: true)

  defp account_row(assigns) do
    # Use leaf name for child accounts, full name for top-level
    display_name =
      if assigns.depth > 0 do
        Account.leaf_name(assigns.account.name)
      else
        assigns.account.name
      end

    assigns = assign(assigns, :display_name, display_name)

    ~H"""
    <tr
      class="border-b border-neutral hover:bg-base-200 transition-colors cursor-pointer"
      phx-click="edit_account"
      phx-value-id={@account.id}
    >
      <td class="px-6 py-3 text-sm font-mono text-base-content">
        {@account.code}
      </td>
      <td class="px-6 py-3 text-sm text-base-content">
        <div class="flex items-center" style={"padding-left: #{@depth * 1.5}rem"}>
          <%= if @has_children do %>
            <.icon name="hero-folder" class="size-4 text-base-content/40 mr-2 flex-shrink-0" />
          <% else %>
            <%= if @depth > 0 do %>
              <span class="w-4 mr-2 flex-shrink-0 text-base-content/30">└</span>
            <% end %>
          <% end %>
          <span class={[@depth > 0 && "text-base-content/80"]}>
            {@display_name}
          </span>
        </div>
      </td>
      <td class="px-6 py-3">
        <div class="flex items-center gap-2">
          <div class={[
            "size-2 rounded-full flex-shrink-0",
            @account.type == "asset" && "bg-info",
            @account.type == "liability" && "bg-warning",
            @account.type == "equity" && "bg-secondary",
            @account.type == "revenue" && "bg-success",
            @account.type == "expense" && "bg-error"
          ]} />
          <span class="text-sm text-base-content">
            {if @account.sub_type, do: format_sub_type_label(@account.sub_type), else: format_type_label(@account.type)}
          </span>
        </div>
      </td>
      <td class="px-6 py-3 text-sm text-base-content/70">
        {@account.source_system}
      </td>
      <td class="px-6 py-3">
        <form id={"slot-form-#{@account.id}"} phx-change="assign_slot">
          <input type="hidden" name="account_id" value={@account.id} />
          <select
            name="slot"
            class="px-2 py-1 text-xs border border-neutral rounded bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary min-w-[140px]"
          >
            <option value="">No slot</option>
            <%= for {slot, info} <- @slot_descriptions do %>
              <option value={slot} selected={@account.slot == slot}>
                {slot} - {info.name}
              </option>
            <% end %>
          </select>
        </form>
      </td>
      <td class="px-6 py-3">
        <span class={[
          "px-2 py-0.5 text-xs font-medium rounded",
          @account.active && "bg-success/20 text-success",
          not @account.active && "bg-base-300 text-base-content/50"
        ]}>
          {if @account.active, do: "Active", else: "Inactive"}
        </span>
      </td>
      <td class="px-6 py-3">
        <.link
          navigate={~p"/ledger/accounts/#{@account.id}"}
          class="btn btn-ghost btn-sm btn-square"
          title="View register"
        >
          <.icon name="hero-book-open" class="size-4" />
        </.link>
      </td>
    </tr>
    """
  end

  defp maybe_create_opening_balance(tenant, account, params, actor) do
    raw = params["opening_balance"]

    if is_nil(raw) or raw == "" or raw == "0" do
      {:info, nil}
    else
      case Decimal.parse(raw) do
        {amount, _} ->
          if Decimal.eq?(amount, Decimal.new(0)) do
            {:info, nil}
          else
            date =
              case Date.from_iso8601(params["opening_balance_date"] || "") do
                {:ok, d} -> d
                _ -> Date.utc_today()
              end

            case BalanceAdjustment.create_balance_adjustment(tenant, account, amount, date,
                   actor: actor
                 ) do
              {:ok, _} -> {:info, "Opening balance of #{raw} set as of #{date}"}
              {:error, _} -> {:warning, "Account created but opening balance failed to save"}
            end
          end

        _ ->
          {:info, nil}
      end
    end
  end

  attr(:account, :map, required: true)

  defp account_detail_header(assigns) do
    ~H"""
    <div class="px-6 py-4 border-b border-neutral bg-base-100">
      <div class="flex items-start justify-between gap-4">
        <div class="min-w-0 flex-1">
          <div class="flex items-center gap-3">
            <h1 class="text-lg font-semibold text-base-content truncate">
              {@account.name}
            </h1>
            <span class={[
              "px-2 py-0.5 text-xs font-medium rounded",
              @account.active && "bg-success/20 text-success",
              not @account.active && "bg-base-300 text-base-content/50"
            ]}>
              {if @account.active, do: "Active", else: "Inactive"}
            </span>
            <%= if @account.source_system && @account.source_system != "manual" do %>
              <span class="px-2 py-0.5 text-xs font-medium rounded bg-base-300 text-base-content/70">
                {@account.source_system}
              </span>
            <% end %>
          </div>
          <div class="mt-1 text-sm text-base-content/60">
            {@account.code}
            <%= if @account.sub_type do %>
              · {format_sub_type_label(@account.sub_type)}
            <% end %>
          </div>
        </div>

        <div class="flex items-center gap-2 flex-shrink-0">
          <.link
            navigate={~p"/ledger/accounts/#{@account.id}"}
            class="btn btn-ghost btn-sm gap-1"
          >
            <.icon name="hero-book-open" class="size-4" /> Register
          </.link>
          <div class="dropdown dropdown-end">
            <label tabindex="0" class="btn btn-ghost btn-sm btn-square">
              <.icon name="hero-ellipsis-horizontal" class="size-5" />
            </label>
            <ul tabindex="0" class="dropdown-content z-10 menu p-1 shadow-lg bg-base-100 rounded-lg border border-neutral w-48 mt-1">
              <li>
                <button
                  phx-click="toggle_active"
                  phx-value-account_id={@account.id}
                  class={if(@account.active, do: "text-warning", else: "text-success")}
                >
                  <.icon name={if(@account.active, do: "hero-no-symbol", else: "hero-check-circle")} class="size-4" />
                  {if @account.active, do: "Deactivate", else: "Activate"}
                </button>
              </li>
            </ul>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr(:slot_descriptions, :map, required: true)
  attr(:editing_account, :map, default: nil)
  attr(:parent_account_groups, :list, default: [])
  attr(:selected_parent_id, :string, default: nil)
  attr(:grouped_sub_types_for_select, :list, required: true)
  attr(:panel_mode, :atom, required: true)
  attr(:form_params, :map, default: %{})

  defp account_form(assigns) do
    is_edit = assigns.panel_mode == :edit
    account = assigns.editing_account || %{}
    form_params = assigns.form_params

    # In create mode, use form_params to preserve user input across re-renders.
    # In edit mode, form_params override the account's persisted values when the user changes them.
    field_value = fn field, default ->
      string_field = to_string(field)

      case Map.get(form_params, string_field) do
        nil -> Map.get(account, field, default)
        val -> val
      end
    end

    assigns =
      assigns
      |> assign(:is_edit, is_edit)
      |> assign(:account, account)
      |> assign(:field_value, field_value)
      |> assign(:submit_event, if(is_edit, do: "update_account", else: "create_account"))
      |> assign(:button_text, if(is_edit, do: "Save Changes", else: "Create Account"))

    ~H"""
    <div>
      <.form for={%{}} id="account-form" phx-submit={@submit_event} phx-change="validate_account">
        <div class="p-6 space-y-6">
          <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
            <h3 class="text-sm font-medium text-base-content mb-4">Account Details</h3>
            <div class="space-y-4">
              <div>
                <label class="block text-sm font-medium text-base-content mb-1">
                  Code <%= if @is_edit, do: "*", else: "" %>
                </label>
                <input
                  type="text"
                  name="account[code]"
                  value={@field_value.(:code, "")}
                  required={@is_edit}
                  placeholder={if @is_edit, do: "e.g., 1100", else: "Leave blank to auto-generate"}
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
                />
                <%= unless @is_edit do %>
                  <p class="text-xs text-base-content/50 mt-1">
                    Account codes are auto-generated if left blank (e.g., 1100, 6010)
                  </p>
                <% end %>
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content mb-1">Name *</label>
                <input
                  type="text"
                  name="account[name]"
                  value={@field_value.(:name, "")}
                  required
                  placeholder="e.g., Accounts Receivable"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content mb-1">Account Type *</label>
                <.live_component
                  module={SearchableSelect}
                  id="account-type-select"
                  name="account[sub_type]"
                  value={@field_value.(:sub_type, nil)}
                  grouped={true}
                  groups={@grouped_sub_types_for_select}
                  placeholder="Search account types..."
                  on_select="sub_type_selected"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content mb-1">Parent Account</label>
                <.live_component
                  module={SearchableSelect}
                  id="parent-account-select"
                  name="account[parent_account_id]"
                  value={@selected_parent_id}
                  grouped={true}
                  groups={@parent_account_groups}
                  placeholder="Search accounts..."
                  on_select="parent_account_selected"
                />
                <p class="text-xs text-base-content/50 mt-1">
                  Use for sub-accounts like "Travel:Airfare"
                </p>
              </div>
            </div>
          </div>

          <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
            <h3 class="text-sm font-medium text-base-content mb-4">Additional Details</h3>
            <div class="space-y-4">
              <div>
                <label class="block text-sm font-medium text-base-content mb-1">Slot</label>
                <select
                  name="account[slot]"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
                >
                  <option value="">No slot</option>
                  <%= for {slot, info} <- @slot_descriptions do %>
                    <option value={slot} selected={@field_value.(:slot, nil) == slot}>
                      {slot} - {info.name}
                    </option>
                  <% end %>
                </select>
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content mb-1">Description</label>
                <textarea
                  name="account[description]"
                  rows="2"
                  placeholder="Optional description..."
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
                >{@field_value.(:description, "")}</textarea>
              </div>
            </div>
          </div>

          <%= unless @is_edit do %>
            <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
              <h3 class="text-sm font-medium text-base-content mb-4">Opening Balance</h3>
              <p class="text-xs text-base-content/50 mb-3">
                Optional. Creates a journal entry to set this account's starting balance.
              </p>
              <div class="grid grid-cols-2 gap-4">
                <div>
                  <label class="block text-sm font-medium text-base-content mb-1">Amount</label>
                  <input
                    type="number"
                    name="account[opening_balance]"
                    step="0.01"
                    placeholder="0.00"
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
                  />
                </div>
                <div>
                  <label class="block text-sm font-medium text-base-content mb-1">As of Date</label>
                  <input
                    type="date"
                    name="account[opening_balance_date]"
                    value={Date.to_iso8601(Date.utc_today())}
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
                  />
                </div>
              </div>
            </div>
          <% end %>
        </div>
      </.form>
    </div>
    """
  end
end
