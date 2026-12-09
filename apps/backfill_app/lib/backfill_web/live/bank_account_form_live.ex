# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountFormLive do
  @moduledoc """
  LiveView for editing bank account settings.

  Supports:
  - Editing display name/nickname
  - Linking to GL account
  - Setting import start date
  - Toggling active status
  """
  use BackfillWeb, :live_view

  alias Backfill.Domains.Banking
  alias Backfill.Domains.Ledger
  alias Backfill.Stripe.Config, as: StripeConfig
  alias Backfill.Stripe.FinancialConnections.Client, as: StripeClient
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Helpers.AccountOptions

  require Logger

  @impl true
  def mount(_params, _session, socket) do
    tenant_user = socket.assigns[:current_tenant_user]
    is_admin = tenant_user && tenant_user.role == :admin

    unless is_admin do
      {:ok, push_navigate(socket, to: "/")}
    else
      tenant = socket.assigns.selected_tenant

      if connected?(socket) do
        Phoenix.PubSub.subscribe(Backfill.PubSub, "tenant:#{tenant.id}:bank_accounts")
      end

      {:ok,
       socket
       |> assign(:tenant, tenant)
       |> assign(
         :browser_api_token,
         BackfillWeb.BrowserApi.sign(
           socket.assigns[:current_user],
           tenant,
           tenant_user,
           socket.assigns[:user_token],
           socket.assigns[:impersonation_token]
         )
       )
       |> assign(:current_page, :banking)
       |> assign(:toolbar_width, :contained)
       |> assign(:page_title, "Edit Bank Account")
       |> assign(:form, to_form(default_form_data()))
       |> assign(:bank_account, nil)
       |> assign(:gl_accounts, [])
       |> assign(:gl_account_options, [])
       |> assign(:submitting, false)
       |> assign(:linking, false), layout: false}
    end
  end

  @impl true
  def handle_params(%{"account_id" => id}, _uri, socket) do
    socket = load_bank_account(socket, id)
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app {assigns}>
      <div class="max-w-2xl mx-auto py-8 px-4">
        <%!-- Header --%>
        <div class="mb-6">
          <.link navigate={back_path(@bank_account)} class="text-sm text-primary hover:underline">
            &larr; Back to Bank Account
          </.link>
          <h1 class="text-2xl font-semibold text-base-content mt-2"><%= @page_title %></h1>
          <%= if @bank_account do %>
            <p class="text-sm text-base-content/60 mt-1">
              <%= @bank_account.institution_name %> &bull; <%= @bank_account.mask %>
            </p>
          <% end %>
        </div>

        <%!-- Form --%>
        <.form id="bank-account-settings-form" for={@form} phx-change="validate" phx-submit="save" class="space-y-6">
          <%!-- Account Details --%>
          <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
            <h3 class="text-sm font-medium text-base-content mb-4">Account Details</h3>
            <div class="space-y-4">
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Display Name <span class="text-error">*</span>
                </label>
                <input
                  type="text"
                  name="bank_account[name]"
                  value={@form[:name].value}
                  required
                  placeholder="e.g., Chase Business Checking"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
                <p class="text-xs text-base-content/60 mt-1">
                  A friendly name to identify this account
                </p>
              </div>

              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Account Type
                </label>
                <input
                  type="text"
                  value={format_account_type(@bank_account)}
                  disabled
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-200 text-base-content/60"
                />
              </div>
            </div>
          </div>

          <%!-- Ledger Linking --%>
          <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
            <h3 class="text-sm font-medium text-base-content mb-4">Ledger Account</h3>
            <div class="space-y-4">
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  GL Account
                </label>
                <.live_component
                  module={SearchableSelect}
                  id="gl-account-select"
                  name="bank_account[gl_account_id]"
                  value={@form[:gl_account_id].value}
                  options={@gl_account_options}
                  placeholder="Search GL accounts..."
                  on_select="select_gl_account"
                />
                <p class="text-xs text-base-content/60 mt-1">
                  Link this bank account to a general ledger account for posting transactions
                </p>
              </div>
            </div>
          </div>

          <%!-- Bank Connection --%>
          <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
            <h3 class="text-sm font-medium text-base-content mb-4">Bank Connection</h3>
            <div class="space-y-4">
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Import Start Date
                </label>
                <input
                  type="date"
                  name="bank_account[import_start_date]"
                  value={@form[:import_start_date].value}
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
                <p class="text-xs text-base-content/60 mt-1">
                  Only import transactions on or after this date. Leave blank to import all available transactions.
                </p>
              </div>

              <div class="pt-4 border-t border-neutral/50 space-y-3">
                <%= if @bank_account && @bank_account.status == :active && @bank_account.source_system != "manual" do %>
                  <div class="flex items-center gap-2">
                    <span class="inline-block w-2 h-2 rounded-full bg-success"></span>
                    <span class="text-sm font-medium text-base-content">
                      Connected to <%= @bank_account.institution_name %>
                    </span>
                  </div>
                  <div class="flex items-center justify-between text-sm">
                    <span class="text-base-content/60">Connected Since</span>
                    <span class="text-base-content"><%= format_date_short(@bank_account.inserted_at) %></span>
                  </div>
                <% else %>
                  <div class="flex items-center gap-2">
                    <span class="inline-block w-2 h-2 rounded-full bg-base-content/30"></span>
                    <span class="text-sm text-base-content/60">Not connected</span>
                  </div>
                <% end %>

                <%= if @bank_account && @bank_account.last_import_at do %>
                  <div id="bank-account-last-import" class="flex items-center justify-between text-sm">
                    <span class="text-base-content/60">Last Successful Import</span>
                    <span class="text-base-content"><%= format_datetime(@bank_account.last_import_at) %></span>
                  </div>
                <% end %>
                <%= if @bank_account && @bank_account.last_transaction_date do %>
                  <div id="bank-account-last-transaction" class="flex items-center justify-between text-sm">
                    <span class="text-base-content/60">Last Transaction Date</span>
                    <span class="text-base-content"><%= @bank_account.last_transaction_date %></span>
                  </div>
                <% end %>

                <%= if @bank_account && (@bank_account.last_import_at || @bank_account.last_transaction_date) do %>
                  <p class="text-xs text-base-content/60">
                    Dates reflect the last successful import. A partial import may contain newer transactions.
                  </p>
                <% end %>

                <%= if @bank_account && @bank_account.last_refresh_error do %>
                  <div id="bank-account-sync-error" role="alert" class="text-sm text-error">
                    {@bank_account.last_refresh_error}
                  </div>
                <% end %>

                <%= if @bank_account && @bank_account.status == :active && @bank_account.source_system != "manual" do %>
                  <button
                    type="button"
                    phx-click="unlink"
                    data-confirm="Unlink this bank connection? The account and all transactions will be preserved, but automatic syncing will stop."
                    class="text-sm text-error hover:underline"
                  >
                    Unlink Connection
                  </button>
                <% else %>
                  <%= if @bank_account && @bank_account.source_system != "manual" do %>
                    <button
                      type="button"
                      id="relink-settings-btn"
                      phx-hook="StripeFcLink"
                      phx-click="start_linking"
                      disabled={@linking}
                      class="text-sm text-primary hover:underline"
                    >
                      <%= if @linking do %>
                        <span class="loading loading-spinner loading-xs"></span>
                      <% end %>
                      Re-link Connection
                    </button>
                  <% end %>
                <% end %>
              </div>
            </div>
          </div>

          <%!-- Actions --%>
          <div class="flex items-center justify-between">
            <button
              type="button"
              phx-click="delete"
              data-confirm="Are you sure you want to delete this bank account? This will also delete all associated transactions."
              class="px-4 py-2 text-sm font-medium rounded-full text-error hover:bg-error/10 transition"
            >
              Delete Account
            </button>
            <div class="flex items-center gap-3">
              <.link
                navigate={back_path(@bank_account)}
                class="px-4 py-2 text-sm font-medium rounded-full bg-base-300 hover:bg-base-200 transition"
              >
                Cancel
              </.link>
              <button
                type="submit"
                disabled={@submitting}
                class="px-4 py-2 text-sm font-medium rounded-full bg-primary text-primary-content hover:bg-primary/90 transition disabled:opacity-50"
              >
                <%= if @submitting, do: "Saving...", else: "Save Settings" %>
              </button>
            </div>
          </div>
        </.form>
      </div>
    </Layouts.app>
    """
  end

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_event("validate", %{"bank_account" => params}, socket) do
    form = to_form(params)
    {:noreply, assign(socket, :form, form)}
  end

  @impl true
  def handle_event("delete", _params, socket) do
    tenant = socket.assigns.tenant
    bank_account = socket.assigns.bank_account

    case Banking.delete_bank_account(bank_account, tenant: tenant.id, actor: socket.assigns.actor) do
      :ok ->
        disconnect_from_stripe_fc(bank_account)

        {:noreply,
         socket
         |> put_flash(:success, "Bank account deleted")
         |> push_navigate(to: ~p"/banking")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to delete: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("unlink", _params, socket) do
    tenant = socket.assigns.tenant
    bank_account = socket.assigns.bank_account

    case Banking.unlink_bank_account(bank_account,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, updated} ->
        disconnect_from_stripe_fc(bank_account)

        {:noreply,
         socket
         |> assign(:bank_account, updated)
         |> put_flash(:success, "Bank account unlinked from Stripe")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to unlink: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("start_linking", _params, socket) do
    tenant = socket.assigns.tenant

    {:noreply,
     socket
     |> assign(:linking, true)
     |> push_event("fc:start_linking", %{
       tenant_id: tenant.id,
       api_origin: BackfillWeb.BrowserApi.base_url(),
       browser_api_token: socket.assigns[:browser_api_token]
     })}
  end

  @impl true
  def handle_event("fc:session_created", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("fc:accounts_linked", _params, socket) do
    socket =
      socket
      |> assign(:linking, false)
      |> put_flash(:success, "Bank account re-linked successfully")
      |> load_bank_account(socket.assigns.bank_account.id)

    {:noreply, socket}
  end

  @impl true
  def handle_event("fc:linking_cancelled", _params, socket) do
    {:noreply,
     socket
     |> assign(:linking, false)}
  end

  @impl true
  def handle_event("fc:linking_error", %{"error" => error}, socket) do
    Logger.error("FC linking error on settings page", error: error)

    {:noreply,
     socket
     |> assign(:linking, false)
     |> put_flash(:error, "Failed to re-link: #{error}")}
  end

  @impl true
  def handle_event("save", %{"bank_account" => params}, socket) do
    socket = assign(socket, :submitting, true)
    tenant = socket.assigns.tenant
    bank_account = socket.assigns.bank_account

    update_params = %{
      name: params["name"],
      gl_account_id: if(params["gl_account_id"] != "", do: params["gl_account_id"]),
      import_start_date: parse_date(params["import_start_date"])
    }

    case Banking.update_bank_account(bank_account, update_params,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> put_flash(:success, "Bank account settings updated")
         |> push_navigate(to: ~p"/banking/#{updated.id}")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Failed to update: #{inspect(reason)}")}
    end
  end

  # ============================================================================
  # SearchableSelect Callbacks
  # ============================================================================

  @impl true
  def handle_info({"select_gl_account", %{id: id}}, socket) do
    form_data = Map.put(socket.assigns.form.params, "gl_account_id", id)
    {:noreply, assign(socket, :form, to_form(form_data))}
  end

  def handle_info(
        {:bank_account_updated, account_id},
        %{assigns: %{bank_account: %{id: account_id}}} = socket
      ) do
    {:noreply, refresh_bank_account(socket, account_id)}
  end

  def handle_info({:bank_account_updated, _account_id}, socket), do: {:noreply, socket}

  def handle_info(
        {:bank_account_sync_failed, account_id, message},
        %{assigns: %{bank_account: %{id: account_id}}} = socket
      ) do
    socket = refresh_bank_account(socket, account_id)
    bank_account = %{socket.assigns.bank_account | last_refresh_error: message}
    {:noreply, assign(socket, :bank_account, bank_account)}
  end

  def handle_info({:bank_account_sync_failed, _account_id, _message}, socket),
    do: {:noreply, socket}

  # ============================================================================
  # Data Loading
  # ============================================================================

  defp refresh_bank_account(socket, account_id) do
    case Banking.get_bank_account(account_id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, %{id: ^account_id} = bank_account} -> assign(socket, :bank_account, bank_account)
      _ -> socket
    end
  end

  defp load_bank_account(socket, id) do
    tenant = socket.assigns.tenant

    opts = [tenant: tenant.id, actor: socket.assigns.actor]

    case Banking.get_bank_account(id, opts) do
      {:ok, bank_account} ->
        # Load GL accounts for dropdown - filter to appropriate types
        gl_accounts = load_gl_accounts(bank_account.account_type, opts)

        # Build hierarchical options for searchable select
        # Accounts are already filtered by type in load_gl_accounts, so no additional filter needed
        gl_account_options = AccountOptions.hierarchical_account_options(gl_accounts)

        form_data = %{
          "name" => bank_account.name,
          "gl_account_id" => bank_account.gl_account_id && to_string(bank_account.gl_account_id),
          "import_start_date" => format_date(bank_account.import_start_date)
        }

        socket
        |> assign(:bank_account, bank_account)
        |> assign(:gl_accounts, gl_accounts)
        |> assign(:gl_account_options, gl_account_options)
        |> assign(:form, to_form(form_data))
        |> assign(:page_title, "Edit Bank Account • #{bank_account.name}")

      {:error, _} ->
        socket
        |> put_flash(:error, "Bank account not found")
        |> push_navigate(to: ~p"/banking")
    end
  end

  defp load_gl_accounts(account_type, opts) do
    # For credit cards, show liability accounts; for bank accounts, show asset accounts
    gl_type =
      case account_type do
        "credit_card" -> "liability"
        _ -> "asset"
      end

    case Ledger.list_accounts_by_type(gl_type, opts) do
      {:ok, accounts} -> accounts
      {:error, _} -> []
    end
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp disconnect_from_stripe_fc(bank_account) do
    fc_account_id = get_in(bank_account.metadata || %{}, ["fc_account_id"])

    if fc_account_id do
      # Use platform FC API key for disconnection
      api_key = StripeConfig.api_key()

      if api_key do
        case StripeClient.disconnect_account(fc_account_id, api_key) do
          {:ok, _} ->
            Logger.info("Disconnected FC account from Stripe",
              fc_account_id: fc_account_id,
              bank_account_id: bank_account.id
            )

          {:error, reason} ->
            # Log but don't fail - we still want to delete locally
            Logger.warning("Failed to disconnect FC account from Stripe",
              fc_account_id: fc_account_id,
              bank_account_id: bank_account.id,
              reason: inspect(reason)
            )
        end
      else
        Logger.warning("STRIPE_API_KEY not configured, skipping FC disconnection",
          bank_account_id: bank_account.id
        )
      end
    end
  end

  defp default_form_data do
    %{
      "name" => "",
      "gl_account_id" => nil,
      "import_start_date" => ""
    }
  end

  defp back_path(nil), do: ~p"/banking"
  defp back_path(bank_account), do: ~p"/banking/#{bank_account.id}"

  defp format_account_type(nil), do: ""

  defp format_account_type(bank_account) do
    case bank_account.account_type do
      "checking" -> "Checking Account"
      "savings" -> "Savings Account"
      "credit_card" -> "Credit Card"
      "money_market" -> "Money Market"
      other -> String.capitalize(other || "Unknown")
    end
  end

  defp format_date(nil), do: ""
  defp format_date(%Date{} = date), do: Date.to_iso8601(date)
  defp format_date(_), do: ""

  defp format_date_short(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date_short(_), do: ""

  defp parse_date(""), do: nil
  defp parse_date(nil), do: nil

  defp parse_date(date_string) when is_binary(date_string) do
    case Date.from_iso8601(date_string) do
      {:ok, date} -> date
      {:error, _} -> nil
    end
  end

  defp format_datetime(nil), do: ""

  defp format_datetime(%DateTime{} = dt) do
    Calendar.strftime(dt, "%b %d, %Y at %I:%M %p")
  end
end
