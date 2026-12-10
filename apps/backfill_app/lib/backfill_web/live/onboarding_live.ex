# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.OnboardingLive do
  @moduledoc """
  Main LiveView for the onboarding wizard.

  Guides new users through setting up their business in Backfill:
  1. Welcome - Introduction and feature highlights
  2. COA - Chart of accounts template selection
  3. Bank - Connect bank account via Stripe Financial Connections
  4. Complete - Success state and next steps

  Note: Company information (name, business type, industry) is now collected
  during signup, so there's no separate company step in onboarding.
  """
  use BackfillWeb, :live_view

  alias Backfill.Onboarding
  alias Backfill.COA.Templates

  require Logger

  @steps [:welcome, :coa, :bank, :complete]

  @impl true
  def mount(_params, _session, socket) do
    # Get tenant from assigns (set by auth hooks)
    tenant = socket.assigns[:current_tenant]

    # Store the tenant's saved step for resuming
    saved_step = if tenant, do: tenant.onboarding_step || :welcome, else: :welcome
    saved_step = if saved_step == :agent, do: :bank, else: saved_step

    socket =
      socket
      |> assign(:page_title, "Setup Your Business")
      |> assign(:tenant, tenant)
      |> assign(
        :browser_api_token,
        BackfillWeb.BrowserApi.sign(
          socket.assigns[:current_user],
          tenant,
          socket.assigns[:current_tenant_user],
          socket.assigns[:user_token],
          socket.assigns[:impersonation_token]
        )
      )
      |> assign(:saved_step, saved_step)
      |> assign(:current_step, nil)
      |> assign(:coa_templates, Templates.list_templates())
      |> assign(:selected_template, nil)
      |> assign(:bank_connecting, false)
      |> assign(:bank_connected, false)
      |> assign(:linked_accounts, [])

    {:ok, socket, layout: {BackfillWeb.Layouts, :onboarding}}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    step_from_url = params["step"]

    socket =
      cond do
        # No step in URL - redirect to saved step
        is_nil(step_from_url) ->
          push_patch(socket, to: ~p"/onboarding/#{socket.assigns.saved_step}")

        # Valid step in URL - use it
        step_atom = parse_step(step_from_url) ->
          socket = assign(socket, :current_step, step_atom)

          # Initialize step-specific state
          cond do
            step_atom == :coa && socket.assigns.tenant ->
              initialize_coa_step(socket, socket.assigns.tenant)

            step_atom == :bank && socket.assigns.tenant ->
              initialize_bank_step(socket, socket.assigns.tenant)

            true ->
              socket
          end

        # Invalid step - redirect to saved step
        true ->
          push_patch(socket, to: ~p"/onboarding/#{socket.assigns.saved_step}")
      end

    {:noreply, socket}
  end

  defp parse_step(step_string) when is_binary(step_string) do
    step_atom = String.to_existing_atom(step_string)
    if step_atom in @steps, do: step_atom, else: nil
  rescue
    ArgumentError -> nil
  end

  defp parse_step(_), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <div class="min-h-screen bg-gradient-to-br from-slate-50 to-slate-100">
      <div class="mx-auto max-w-3xl px-4 py-8 sm:py-12">
        <!-- Step content -->
        <div>
          <%= case @current_step do %>
            <% :welcome -> %>
              <.welcome_step tenant={@tenant} />
            <% :coa -> %>
              <.coa_step
                templates={@coa_templates}
                selected_template={@selected_template}
                tenant={@tenant}
              />
            <% :bank -> %>
              <.bank_step
                connecting={@bank_connecting}
                connected={@bank_connected}
                linked_accounts={@linked_accounts}
                tenant={@tenant}
              />
            <% :complete -> %>
              <.complete_step tenant={@tenant} />
            <% _ -> %>
              <.welcome_step tenant={@tenant} />
          <% end %>
        </div>

    <!-- Navigation -->
        <.step_navigation
          current_step={@current_step}
          can_continue={can_continue?(@current_step, assigns)}
          show_back={@current_step not in [:welcome, :complete]}
          show_skip={@current_step == :bank}
          tenant={@tenant}
        />
      </div>
    </div>
    """
  end

  # Step Components

  defp welcome_step(assigns) do
    ~H"""
    <div class="rounded-2xl bg-white p-5 shadow-lg sm:p-12">
      <div class="text-center">
        <div class="mx-auto flex h-16 w-16 items-center justify-center rounded-full bg-emerald-100">
          <.icon name="hero-sparkles" class="h-8 w-8 text-emerald-600" />
        </div>
        <h1 class="mt-6 text-3xl font-bold text-slate-900">
          <%= if @tenant && @tenant.name do %>
            Welcome, {@tenant.name}!
          <% else %>
            Welcome to Backfill
          <% end %>
        </h1>
        <p class="mt-3 text-lg text-slate-600">
          Let's set up your books in a few minutes
        </p>
      </div>

      <div class="mt-10 grid gap-4 sm:grid-cols-2">
        <.feature_card
          icon="hero-document-currency-dollar"
          title="Invoice with Stripe"
          description="Create and send invoices, get paid using your own Stripe account"
        />
        <.feature_card
          icon="hero-receipt-percent"
          title="Expense Management"
          description="Track and categorize your business expenses"
        />
        <.feature_card
          icon="hero-chart-bar"
          title="Financial Reports"
          description="View and export your company financial statements"
        />
        <.feature_card
          icon="hero-building-library"
          title="Automatic Bank Import"
          description="Connect your bank and sync transactions automatically"
        />
        <.feature_card
          icon="hero-arrows-right-left"
          title="Connected Workflows"
          description="Connect your business systems and automate accounting workflows"
        />
        <.feature_card
          icon="hero-arrow-trending-up"
          title="And More"
          description="As your business grows, Backfill grows with you"
        />
      </div>
    </div>
    """
  end

  defp feature_card(assigns) do
    ~H"""
    <div class="flex items-start space-x-4 rounded-lg border border-slate-200 p-4">
      <div class="flex h-10 w-10 flex-shrink-0 items-center justify-center rounded-lg bg-slate-100">
        <.icon name={@icon} class="h-5 w-5 text-slate-700" />
      </div>
      <div>
        <h3 class="font-semibold text-slate-900">{@title}</h3>
        <p class="mt-1 text-sm text-slate-600">{@description}</p>
      </div>
    </div>
    """
  end

  defp coa_step(assigns) do
    ~H"""
    <div class="rounded-2xl bg-white p-5 shadow-lg sm:p-12">
      <div class="text-center">
        <h2 class="text-2xl font-bold text-slate-900">Set up your chart of accounts</h2>
        <p class="mt-2 text-slate-600">
          We'll create the accounts you need to track your finances
        </p>
      </div>

      <div class="mt-8 space-y-4">
        <%= for template <- @templates do %>
          <button
            type="button"
            phx-click="select_template"
            phx-value-template={template.key}
            class={[
              "w-full rounded-lg border-2 p-4 text-left transition-all",
              if(@selected_template == template.key,
                do: "border-slate-900 bg-slate-50 ring-2 ring-slate-900/10",
                else: "border-slate-200 hover:border-slate-300 hover:bg-slate-50"
              )
            ]}
          >
            <div class="flex items-center justify-between">
              <div>
                <h3 class="font-semibold text-slate-900">{template.name}</h3>
                <p class="mt-1 text-sm text-slate-600">{template.description}</p>
              </div>
              <%= if @selected_template == template.key do %>
                <div class="flex h-6 w-6 items-center justify-center rounded-full bg-slate-900">
                  <.icon name="hero-check" class="h-4 w-4 text-white" />
                </div>
              <% else %>
                <div class="h-6 w-6 rounded-full border-2 border-slate-300"></div>
              <% end %>
            </div>
          </button>
        <% end %>

        <button
          type="button"
          phx-click="select_template"
          phx-value-template="manual"
          class={[
            "w-full rounded-lg border-2 p-4 text-left transition-all",
            if(@selected_template == "manual",
              do: "border-slate-900 bg-slate-50 ring-2 ring-slate-900/10",
              else: "border-slate-200 hover:border-slate-300 hover:bg-slate-50"
            )
          ]}
        >
          <div class="flex items-center justify-between">
            <div>
              <h3 class="font-semibold text-slate-900">I'll upload my existing accounts</h3>
              <p class="mt-1 text-sm text-slate-600">
                Export your accounts from QuickBooks or elsewhere and upload a CSV/XLSX file
              </p>
            </div>
            <%= if @selected_template == "manual" do %>
              <div class="flex h-6 w-6 items-center justify-center rounded-full bg-slate-900">
                <.icon name="hero-check" class="h-4 w-4 text-white" />
              </div>
            <% else %>
              <div class="h-6 w-6 rounded-full border-2 border-slate-300"></div>
            <% end %>
          </div>
        </button>
      </div>

      <p class="mt-6 text-center text-sm text-slate-500">
        Don't worry, you can customize your accounts later
      </p>
    </div>
    """
  end

  defp bank_step(assigns) do
    ~H"""
    <div class="rounded-2xl bg-white p-5 shadow-lg sm:p-12" id="bank-step" phx-hook="StripeFcLink">
      <div class="text-center">
        <div class="mx-auto flex h-16 w-16 items-center justify-center rounded-full bg-slate-100">
          <.icon name="hero-building-library" class="h-8 w-8 text-slate-600" />
        </div>
        <h2 class="mt-6 text-2xl font-bold text-slate-900">Connect your bank account</h2>
        <p class="mt-2 text-slate-600">
          Connecting your bank lets us automatically import transactions
        </p>
      </div>

      <div class="mt-8">
        <%= if @connected do %>
          <div class="rounded-lg border border-emerald-200 bg-emerald-50 p-6">
            <div class="flex items-center">
              <div class="flex h-10 w-10 items-center justify-center rounded-full bg-emerald-100">
                <.icon name="hero-check" class="h-6 w-6 text-emerald-600" />
              </div>
              <div class="ml-4">
                <p class="font-semibold text-emerald-900">
                  <%= if length(@linked_accounts) > 1 do %>
                    {length(@linked_accounts)} bank accounts connected!
                  <% else %>
                    Bank account connected!
                  <% end %>
                </p>
                <p class="text-sm text-emerald-700">We'll start importing your transactions</p>
              </div>
            </div>
            <%= if length(@linked_accounts) > 0 do %>
              <ul class="mt-4 space-y-2">
                <%= for account <- @linked_accounts do %>
                  <li class="flex items-center justify-between rounded-md bg-white px-3 py-2 text-sm">
                    <span class="font-medium text-slate-900">
                      {account["institution_name"] || "Bank Account"} •••• {account["mask"]}
                    </span>
                    <span class="text-slate-500">{account["account_type"]}</span>
                  </li>
                <% end %>
              </ul>
            <% end %>
          </div>
        <% else %>
          <button
            type="button"
            phx-click="connect_bank"
            disabled={@connecting}
            class="w-full rounded-lg bg-slate-900 px-6 py-4 font-semibold text-white shadow-lg transition-all hover:bg-slate-800 focus:outline-none focus:ring-2 focus:ring-slate-500 focus:ring-offset-2 disabled:opacity-50"
          >
            <%= if @connecting do %>
              <span class="flex items-center justify-center">
                <div class="mr-2 h-5 w-5 animate-spin rounded-full border-2 border-white border-t-transparent">
                </div>
                Connecting...
              </span>
            <% else %>
              <span class="flex items-center justify-center">
                <.icon name="hero-link" class="mr-2 h-5 w-5" /> Connect Bank Account
              </span>
            <% end %>
          </button>
        <% end %>
      </div>

      <div class="mt-8 rounded-lg bg-slate-50 p-4">
        <h4 class="font-medium text-slate-900">Why connect your bank?</h4>
        <ul class="mt-2 space-y-2 text-sm text-slate-600">
          <li class="flex items-start">
            <.icon name="hero-check-circle" class="mr-2 h-5 w-5 text-emerald-500" />
            Transactions import automatically, no manual entry required
          </li>
          <li class="flex items-start">
            <.icon name="hero-check-circle" class="mr-2 h-5 w-5 text-emerald-500" />
            Set up rules to categorize expenses as they come in
          </li>
          <li class="flex items-start">
            <.icon name="hero-check-circle" class="mr-2 h-5 w-5 text-emerald-500" />
            Your bank balance stays up to date in your financial reports
          </li>
        </ul>
      </div>

      <p class="mt-5 text-center text-sm text-slate-500">
        Powered by <a
          href="https://stripe.com/financial-connections"
          class="text-slate-700 underline hover:text-slate-900"
        >Stripe Financial Connections</a>.<br />Your credentials are never stored with us.
      </p>
    </div>
    """
  end

  defp complete_step(assigns) do
    summary = if assigns.tenant, do: Onboarding.onboarding_summary(assigns.tenant), else: %{}

    {next_action, next_action_text} =
      if assigns.tenant,
        do: Onboarding.suggested_next_action(assigns.tenant),
        else: {:create_invoice, "Create your first invoice"}

    assigns =
      assigns
      |> assign(:summary, summary)
      |> assign(:next_action, next_action)
      |> assign(:next_action_text, next_action_text)

    ~H"""
    <div class="rounded-2xl bg-white p-5 shadow-lg sm:p-12">
      <div class="text-center">
        <div class="mx-auto flex h-20 w-20 items-center justify-center rounded-full bg-emerald-100">
          <.icon name="hero-check-badge" class="h-12 w-12 text-emerald-600" />
        </div>
        <h2 class="mt-6 text-3xl font-bold text-slate-900">You're all set!</h2>
        <p class="mt-2 text-lg text-slate-600">
          Your books are ready to go
        </p>
      </div>

      <div class="mt-8 rounded-lg bg-slate-50 p-6">
        <h3 class="font-semibold text-slate-900">Setup summary</h3>
        <ul class="mt-4 space-y-3">
          <li class="flex items-center">
            <.icon name="hero-check-circle" class="h-5 w-5 text-emerald-500" />
            <span class="ml-3 text-slate-700">Company profile configured</span>
          </li>
          <li class="flex items-center">
            <.icon name="hero-check-circle" class="h-5 w-5 text-emerald-500" />
            <span class="ml-3 text-slate-700">Chart of accounts created</span>
          </li>
          <li class="flex items-center">
            <%= if @summary[:bank_connected] do %>
              <.icon name="hero-check-circle" class="h-5 w-5 text-emerald-500" />
              <span class="ml-3 text-slate-700">Bank account connected</span>
            <% else %>
              <.icon name="hero-minus-circle" class="h-5 w-5 text-slate-400" />
              <span class="ml-3 text-slate-500">Bank account skipped (connect anytime)</span>
            <% end %>
          </li>
        </ul>
      </div>

      <div class="mt-8">
        <h3 class="font-semibold text-slate-900">Suggested next step</h3>
        <a
          href={next_action_url(@next_action)}
          class="mt-4 flex items-center justify-between rounded-lg border border-slate-200 p-4 transition-colors hover:bg-slate-50"
        >
          <div class="flex items-center">
            <div class="flex h-10 w-10 items-center justify-center rounded-full bg-emerald-100">
              <.icon name={next_action_icon(@next_action)} class="h-5 w-5 text-emerald-600" />
            </div>
            <span class="ml-4 font-medium text-slate-900">{@next_action_text}</span>
          </div>
          <.icon name="hero-arrow-right" class="h-5 w-5 text-slate-400" />
        </a>
      </div>
    </div>
    """
  end

  defp step_navigation(assigns) do
    ~H"""
    <div class="mt-8 flex items-center justify-between sm:static fixed bottom-0 left-0 right-0 z-10 bg-white/90 backdrop-blur-sm border-t border-slate-200 sm:border-0 sm:bg-transparent sm:backdrop-blur-none px-4 py-3 sm:p-0">
      <div>
        <%= if @show_back do %>
          <button
            type="button"
            phx-click="go_back"
            class="inline-flex items-center text-sm font-medium text-slate-600 hover:text-slate-900"
          >
            <.icon name="hero-arrow-left" class="mr-2 h-4 w-4" /> Back
          </button>
        <% end %>
      </div>

      <div class="flex items-center space-x-4">
        <%= if @show_skip do %>
          <button
            type="button"
            phx-click="skip_step"
            class="text-sm font-medium text-slate-600 hover:text-slate-900"
          >
            Skip for now
          </button>
        <% end %>

        <%= if @current_step == :complete do %>
          <a
            href="/dashboard"
            class="inline-flex items-center rounded-full bg-slate-900 px-6 py-3 font-semibold text-white shadow-lg transition-all hover:bg-slate-800"
          >
            Go to Dashboard <.icon name="hero-arrow-right" class="ml-2 h-4 w-4" />
          </a>
        <% else %>
          <button
            type="button"
            phx-click="continue"
            disabled={not @can_continue}
            class="inline-flex items-center rounded-full bg-slate-900 px-6 py-3 font-semibold text-white shadow-lg transition-all hover:bg-slate-800 disabled:cursor-not-allowed disabled:opacity-50"
          >
            <%= if @current_step == :welcome do %>
              Get Started
            <% else %>
              Continue
            <% end %>
            <.icon name="hero-arrow-right" class="ml-2 h-4 w-4" />
          </button>
        <% end %>
      </div>
    </div>
    """
  end

  # Event Handlers

  @impl true
  def handle_event("continue", _params, socket) do
    {socket, next_step} = handle_step_continue(socket)

    if next_step do
      {:noreply, push_patch(socket, to: ~p"/onboarding/#{next_step}")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("go_back", _params, socket) do
    previous = Onboarding.previous_step(socket.assigns.current_step)
    {:noreply, push_patch(socket, to: ~p"/onboarding/#{previous}")}
  end

  def handle_event("skip_step", _params, socket) do
    {socket, next_step} =
      case socket.assigns.current_step do
        :bank ->
          if socket.assigns.tenant do
            {:ok, tenant} =
              Onboarding.skip_bank_connection(socket.assigns.tenant,
                actor: socket.assigns[:actor]
              )

            socket
            |> assign(:tenant, tenant)
            |> complete_onboarding_step()
          else
            complete_onboarding_step(socket)
          end

        _ ->
          {socket, nil}
      end

    if next_step do
      {:noreply, push_patch(socket, to: ~p"/onboarding/#{next_step}")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("select_template", %{"template" => template}, socket) do
    # Persist selection immediately so it survives refresh
    if socket.assigns.tenant do
      template_atom =
        if template == "manual", do: :manual, else: String.to_existing_atom(template)

      Backfill.Domains.Platform.update_tenant(
        socket.assigns.tenant,
        %{coa_template: template_atom},
        tenant: socket.assigns.tenant.id,
        actor: socket.assigns[:actor]
      )
    end

    {:noreply, assign(socket, :selected_template, template)}
  end

  def handle_event("connect_bank", _params, socket) do
    tenant = socket.assigns.tenant

    if is_nil(tenant) do
      {:noreply, put_flash(socket, :error, "Unable to connect bank account")}
    else
      {:noreply,
       socket
       |> assign(:bank_connecting, true)
       |> push_event("fc:start_linking", %{
         tenant_id: tenant.id,
         api_origin: BackfillWeb.BrowserApi.base_url(),
         browser_api_token: socket.assigns[:browser_api_token]
       })}
    end
  end

  # Stripe FC callback handlers
  def handle_event("fc:session_created", _params, socket) do
    # Session created, Stripe.js will handle the modal
    {:noreply, socket}
  end

  def handle_event("fc:accounts_linked", %{"accounts" => accounts} = params, socket) do
    pending = params["accounts_pending"] || 0

    message =
      if pending > 0,
        do: "Bank connected. Waiting for account details from Stripe.",
        else: "Successfully linked #{length(accounts)} account(s)"

    Logger.info("FC accounts linked during onboarding", accounts: inspect(accounts))

    {:noreply,
     socket
     |> assign(:bank_connecting, false)
     |> assign(:bank_connected, true)
     |> assign(:linked_accounts, accounts)
     |> put_flash(:success, message)}
  end

  def handle_event("fc:linking_cancelled", _params, socket) do
    {:noreply,
     socket
     |> assign(:bank_connecting, false)}
  end

  def handle_event("fc:linking_error", %{"error" => error}, socket) do
    Logger.error("FC linking error during onboarding", error: error)

    {:noreply,
     socket
     |> assign(:bank_connecting, false)
     |> put_flash(:error, "Failed to link accounts: #{error}")}
  end

  @impl true

  # The authenticated live_session subscribes this view to "user:<id>" and other
  # topics whose messages fall through the session-invalidation hook — drop them
  # instead of crashing on a missing clause.
  def handle_info(_msg, socket), do: {:noreply, socket}

  # Private Helpers

  defp handle_step_continue(socket) do
    case socket.assigns.current_step do
      :welcome -> {persist_step(socket, :coa), :coa}
      :coa -> continue_from_coa(socket)
      :bank -> complete_onboarding_step(socket)
      _ -> {socket, nil}
    end
  end

  # Save COA selection and advance to the bank step
  defp continue_from_coa(socket) do
    template = socket.assigns.selected_template

    cond do
      is_nil(socket.assigns.tenant) or is_nil(template) ->
        {persist_step(socket, :bank), :bank}

      # "manual" selection - skip template application
      template == "manual" ->
        {:ok, tenant} =
          Onboarding.update_step(socket.assigns.tenant, :bank, actor: socket.assigns[:actor])

        socket =
          socket
          |> assign(:tenant, tenant)
          |> assign(:saved_step, :bank)

        {socket, :bank}

      true ->
        case Onboarding.save_coa_selection(socket.assigns.tenant, template,
               actor: socket.assigns[:actor]
             ) do
          {:ok, tenant} ->
            {:ok, tenant} = Onboarding.update_step(tenant, :bank, actor: socket.assigns[:actor])

            socket =
              socket
              |> assign(:tenant, tenant)
              |> assign(:saved_step, :bank)

            {socket, :bank}

          {:error, _} ->
            {put_flash(socket, :error, "Failed to apply template"), nil}
        end
    end
  end

  defp complete_onboarding_step(socket) do
    if socket.assigns.tenant do
      {:ok, tenant} =
        Onboarding.complete_onboarding(socket.assigns.tenant, actor: socket.assigns[:actor])

      socket =
        socket
        |> assign(:tenant, tenant)
        |> assign(:saved_step, :complete)

      {socket, :complete}
    else
      {socket, :complete}
    end
  end

  # Persist the onboarding step to the database so resume works correctly
  defp persist_step(socket, step) do
    if socket.assigns.tenant do
      case Onboarding.update_step(socket.assigns.tenant, step, actor: socket.assigns[:actor]) do
        {:ok, tenant} ->
          socket
          |> assign(:tenant, tenant)
          |> assign(:saved_step, step)

        {:error, _} ->
          socket
      end
    else
      socket
    end
  end

  defp can_continue?(:coa, assigns) do
    # Require template selection before continuing
    not is_nil(assigns.selected_template)
  end

  defp can_continue?(step, _assigns) do
    step in [:welcome, :bank, :complete]
  end

  defp initialize_coa_step(socket, tenant) do
    # Use saved template if exists, otherwise leave unselected
    selected =
      if tenant.coa_template do
        Atom.to_string(tenant.coa_template)
      else
        nil
      end

    assign(socket, :selected_template, selected)
  end

  defp initialize_bank_step(socket, tenant) do
    # Load existing bank accounts for this tenant
    case Backfill.Domains.Banking.list_bank_accounts(
           tenant: tenant.id,
           actor: socket.assigns.actor
         ) do
      {:ok, accounts} when accounts != [] ->
        # Convert to the format expected by the template (string keys to match hook data)
        linked =
          Enum.map(accounts, fn account ->
            %{
              "id" => account.id,
              "institution_name" => account.institution_name,
              "name" => account.name,
              "mask" => account.mask,
              "account_type" => account.account_type
            }
          end)

        socket
        |> assign(:linked_accounts, linked)
        |> assign(:bank_connected, true)

      _ ->
        assign(socket, linked_accounts: [], bank_connected: false)
    end
  end

  defp next_action_url(:connect_bank), do: "/banking"
  defp next_action_url(:view_transactions), do: "/banking"
  defp next_action_url(:create_invoice), do: "/invoices/new"
  defp next_action_url(_), do: "/dashboard"

  defp next_action_icon(:connect_bank), do: "hero-building-library"
  defp next_action_icon(:view_transactions), do: "hero-banknotes"
  defp next_action_icon(:create_invoice), do: "hero-document-text"
  defp next_action_icon(_), do: "hero-home"
end
