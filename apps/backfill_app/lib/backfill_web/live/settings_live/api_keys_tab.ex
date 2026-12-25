# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsLive.ApiKeysTab do
  use BackfillWeb, :live_component

  alias Backfill.ApiClients
  alias Backfill.ApiClients.Profile
  alias Backfill.UserManagement

  import BackfillWeb.CoreComponents, only: [icon: 1]
  import BackfillWeb.SettingsLive, only: [settings_card: 1]

  # Grant, short name for the key list, choice on the form, and what it means.
  @scope_defs [
    {"finance:read", "Records", "All records",
     "Invoices, bills, customers, vendors, accounts and journal entries."},
    {"reports:summary", "Totals only", "Totals only",
     "Report totals for each period. No names, account details or individual records."},
    {"reports:read", "Reports", "Financial reports",
     "Profit & loss, balance sheet, cash flow and the rest."},
    {"banking:read", "Bank accounts", "Bank accounts", "Linked accounts and their balances."},
    {"finance:activity", "Unnamed activity", "Individual amounts and dates",
     "One line per invoice, payment, journal entry and pending bank item, still without names."},
    {"proposals:write", "Send for approval", "Send invoices and payments for approval",
     "Nothing is recorded until a person approves it in the Inbox."},
    {"receivables:write", "Invoices and payments", "Create invoices and record payments",
     "Customer invoices, their PDFs and the payments received for them."},
    {"receivables:approve", "Approve invoices", "Approve invoices",
     "Approve invoices that are waiting for approval."},
    {"journals:create", "Journal entries", "Create journal entries",
     "Save them as drafts or post them."},
    {"banking:categorize", "Categorize withdrawals", "Categorize bank withdrawals",
     "Choose the expense account for withdrawals that don’t have one."},
    {"banking:apply_payment", "Match deposits", "Match bank deposits to invoices",
     "Record a deposit as full payment of one unpaid invoice. USD only."},
    {"finance:write", "Change any record", "Change any record",
     "Create, edit and delete records, including invoices, bills, customers and journal entries."}
  ]

  @narrow_writes ~w(receivables:write receivables:approve journals:create banking:categorize banking:apply_payment)

  # What a key can see decides what else it can be given. "always" is granted
  # with the choice itself.
  @access [
    {"records",
     %{
       always: ["finance:read"],
       see: ~w(reports:read banking:read),
       act: ["proposals:write"] ++ @narrow_writes ++ ["finance:write"]
     }},
    {"totals",
     %{always: ["reports:summary"], see: ["finance:activity"], act: ["proposals:write"]}},
    {"send_only", %{always: ["proposals:write"], see: [], act: ["proposals:write"]}}
  ]

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:tenant, assigns.tenant)
      |> assign(:actor, assigns[:actor])
      |> assign_new(:key_form, fn -> nil end)

    socket =
      if connected?(socket) && !socket.assigns[:loaded] do
        socket
        |> load_api_clients()
        |> assign(:loaded, true)
      else
        socket
        |> assign_new(:api_clients, fn -> [] end)
        |> assign_new(:new_credentials, fn -> nil end)
        |> assign_new(:loaded, fn -> false end)
      end

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="api-keys">
      <.key_form :if={@key_form} form={@key_form} myself={@myself} />
      <div :if={!@key_form} class="space-y-6">
      <div class="flex items-center justify-between">
        <div>
          <h2 class="text-lg font-semibold text-base-content">API Keys</h2>
          <p class="text-sm text-base-content/60">
            Manage API credentials for programmatic access.
          </p>
        </div>
        <button
          phx-click="open_key_form"
          phx-target={@myself}
          class="px-4 py-2 bg-primary text-primary-content rounded-full hover:bg-primary/90 transition text-sm font-medium"
        >
          Generate New Key
        </button>
      </div>

      <%= if @new_credentials do %>
        <div class="bg-success/10 border border-success/30 rounded-lg p-4">
          <div class="flex items-start gap-3">
            <svg
              class="w-5 h-5 text-success mt-0.5"
              fill="none"
              stroke="currentColor"
              viewBox="0 0 24 24"
            >
              <path
                stroke-linecap="round"
                stroke-linejoin="round"
                stroke-width="2"
                d="M9 12l2 2 4-4m6 2a9 9 0 11-18 0 9 9 0 0118 0z"
              />
            </svg>
            <div class="flex-1">
              <h3 class="font-medium text-success">New API Key Created</h3>
              <p class="text-sm text-base-content/60 mt-1 mb-3">
                Copy your API token now. You won't be able to see it again.
              </p>
              <div>
                <label class="block text-xs font-medium text-base-content/60 mb-1">
                  API Token
                </label>
                <div class="flex items-center gap-2">
                  <code class="flex-1 px-3 py-2 bg-base-200 rounded font-mono text-sm break-all">
                    {@new_credentials.token}
                  </code>
                  <button
                    type="button"
                    data-copy={@new_credentials.token}
                    class="px-3 py-2 text-sm font-medium bg-primary text-primary-content rounded hover:bg-primary/90 transition"
                    title="Copy"
                  >
                    <svg class="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                      <path
                        stroke-linecap="round"
                        stroke-linejoin="round"
                        stroke-width="2"
                        d="M8 16H6a2 2 0 01-2-2V6a2 2 0 012-2h8a2 2 0 012 2v2m-6 12h8a2 2 0 002-2v-8a2 2 0 00-2-2h-8a2 2 0 00-2 2v8a2 2 0 002 2z"
                      />
                    </svg>
                  </button>
                </div>
              </div>
              <div class="mt-3 text-sm text-base-content/60">
                Access: {Enum.map_join(@new_credentials.scopes, ", ", &short_name/1)}
              </div>
              <button
                phx-click="dismiss_new_credentials"
                phx-target={@myself}
                class="mt-4 px-4 py-2 text-sm font-medium bg-success text-success-content rounded-full hover:bg-success/90 transition"
              >
                I've copied my token
              </button>
            </div>
          </div>
        </div>
      <% end %>

      <%= if Enum.empty?(@api_clients) do %>
        <.empty_state
          icon="hero-key"
          title="No API keys configured"
          description="Generate API keys to enable programmatic access to your company data."
        />
      <% else %>
        <div class="bg-base-100 rounded-xl border border-neutral/50 shadow-sm overflow-hidden">
          <table class="w-full">
            <thead class="bg-base-200/50 border-b border-neutral/50">
              <tr>
                <th class="px-4 py-3 text-left text-xs font-semibold uppercase tracking-wider text-base-content/60">
                  Name
                </th>
                <th class="px-4 py-3 text-left text-xs font-semibold uppercase tracking-wider text-base-content/60">
                  Access
                </th>
                <th class="px-4 py-3 text-left text-xs font-semibold uppercase tracking-wider text-base-content/60">
                  Token
                </th>
                <th class="px-4 py-3 text-left text-xs font-semibold uppercase tracking-wider text-base-content/60">
                  Created
                </th>
                <th class="px-4 py-3 text-left text-xs font-semibold uppercase tracking-wider text-base-content/60">
                  Expires
                </th>
                <th class="px-4 py-3 text-left text-xs font-semibold uppercase tracking-wider text-base-content/60">
                  Last used
                </th>
                <th class="px-4 py-3 text-left text-xs font-semibold uppercase tracking-wider text-base-content/60">
                  Status
                </th>
                <th class="px-4 py-3 text-right text-xs font-semibold uppercase tracking-wider text-base-content/60">
                  Actions
                </th>
              </tr>
            </thead>
            <tbody class="divide-y divide-neutral/50">
              <%= for client <- @api_clients do %>
                <tr class="hover:bg-base-200/30">
                  <td class="px-4 py-3">
                    <div class="font-medium text-base-content">{client.name}</div>
                  </td>
                  <td class="px-4 py-3">
                    <div class="flex flex-wrap gap-1">
                      <%= if Enum.empty?(client.scopes) do %>
                        <span class="badge badge-ghost badge-sm">none</span>
                      <% else %>
                        <%= for scope <- client.scopes do %>
                          <span class="badge badge-ghost badge-sm" title={scope}>{short_name(scope)}</span>
                        <% end %>
                      <% end %>
                    </div>
                  </td>
                  <td class="px-4 py-3">
                    <code class="text-xs font-mono text-base-content/70 bg-base-200 px-2 py-1 rounded">
                      {client.token_prefix}
                    </code>
                  </td>
                  <td class="px-4 py-3 text-sm text-base-content/60">
                    {format_datetime(client.inserted_at)}
                  </td>
                  <td class="px-4 py-3 text-sm text-base-content/60">
                    {format_expiration(client.expires_at)}
                  </td>
                  <td class="px-4 py-3 text-sm text-base-content/60">
                    {format_datetime(client.last_used_at)}
                  </td>
                  <td class="px-4 py-3">
                    <span class={api_key_status_class(client)}>
                      {api_key_status(client)}
                    </span>
                  </td>
                  <td class="px-4 py-3 text-right">
                    <%= if client.revoked_at do %>
                      <span class="text-xs text-base-content/40">Revoked</span>
                    <% else %>
                      <button
                        phx-click="edit_api_key"
                        phx-target={@myself}
                        phx-value-id={client.id}
                        class="px-2 py-1 text-xs font-medium text-primary hover:bg-primary/10 rounded transition"
                      >
                        Edit
                      </button>
                      <button
                        phx-click="delete_api_key"
                        phx-target={@myself}
                        phx-value-id={client.id}
                        data-confirm="Are you sure you want to revoke this API key? Any applications using it will stop working."
                        class="px-2 py-1 text-xs font-medium text-error hover:bg-error/10 rounded transition"
                      >
                        Revoke
                      </button>
                    <% end %>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      <% end %>

      <.settings_card title="Usage" description="How to authenticate API requests.">
        <div class="space-y-4 text-sm">
          <p class="text-base-content/70">
            Include an
            <code class="px-1.5 py-0.5 bg-base-200 rounded font-mono text-xs">
              Authorization
            </code>
            header with each request:
          </p>
          <div class="bg-base-200 rounded-lg p-4 font-mono text-xs overflow-x-auto">
            <pre class="text-base-content/80">Authorization: Bearer &lt;your_api_token&gt;</pre>
          </div>
          <p class="text-base-content/50 text-xs">
            Keep your API token secret. Do not share it in client-side code or public repositories.
          </p>
        </div>
      </.settings_card>

      </div>
    </div>
    """
  end

  attr(:form, :map, required: true)
  attr(:myself, :any, required: true)

  # A page section rather than a dialog, so the whole form scrolls with the page.
  defp key_form(assigns) do
    assigns = assign(assigns, see: rows(assigns.form, :see), act: rows(assigns.form, :act))

    ~H"""
    <section id="api-key-editor" class="space-y-5">
      <div>
        <button type="button" phx-click="close_key_form" phx-target={@myself}
          class="inline-flex items-center gap-1 text-sm text-base-content/70 hover:text-base-content">
          <.icon name="hero-arrow-left" class="size-4" /> API keys
        </button>
        <h2 class="mt-2 text-lg font-semibold text-base-content">
          {if @form.client, do: "Edit API Key", else: "Create API Key"}
        </h2>
      </div>

      <.form for={%{}} id="api-key-form" phx-change="change_key_form" phx-submit="save_api_key" phx-target={@myself}
        class="overflow-hidden rounded-xl border border-neutral/50 bg-base-100 shadow-sm">
        <input :if={@form.client} type="hidden" name="client_id" value={@form.client.id} />

        <div class="grid gap-4 p-5 sm:grid-cols-2">
          <div>
            <label for="key-name" class="mb-1 block text-sm font-medium text-base-content">Name</label>
            <input type="text" id="key-name" name="name" value={@form.name} placeholder="e.g. Month-end reports"
              required phx-debounce="blur" class="input input-bordered w-full" />
          </div>
          <div>
            <label for="key-expiration" class="mb-1 block text-sm font-medium text-base-content">
              Expiration <span class="font-normal text-base-content/60">(UTC)</span>
            </label>
            <input type="datetime-local" id="key-expiration" name="expires_at" value={@form.expires_at}
              class="input input-bordered w-full" />
            <p class="mt-1 text-xs text-base-content/60">
              {if @form.client, do: "Leave blank to never expire.", else: "Leave blank to expire in one year."}
            </p>
          </div>
        </div>

        <div :if={can_add_access?(@form)} class="flex items-center justify-between gap-3 border-t border-neutral/50 px-5 py-3">
          <span class="font-medium text-base-content">Access</span>
          <button type="button" id="select-all-access" phx-click="select_all_access" phx-target={@myself}
            class="btn btn-outline btn-sm">
            Select all
          </button>
        </div>

        <fieldset id="key-see" class="border-t border-neutral/50 p-5">
          <legend class="float-left mb-3 w-full font-medium text-base-content">How much can this key see?</legend>
          <div class="clear-both space-y-3">
            <div :for={{access, label, description} <- access_choices(@form)}>
              <label class="flex cursor-pointer gap-3">
                <input type="radio" name="access" value={access} checked={@form.access == access}
                  class="radio radio-primary radio-sm mt-0.5" />
                <.choice_text label={label} description={description} />
              </label>
              <div :if={@form.access == access and @see != []} class="mt-3 ml-8 space-y-3">
                <.choice :for={row <- @see} row={row} />
              </div>
            </div>
            <.choice :for={row <- @see} :if={is_nil(@form.access)} row={row} />
          </div>
        </fieldset>

        <fieldset id="key-do" class="border-t border-neutral/50 p-5">
          <legend class="float-left mb-3 w-full font-medium text-base-content">What can it do?</legend>
          <div class="clear-both space-y-3">
            <p :if={@act == []} class="text-sm text-base-content/70">Nothing. It can only read.</p>
            <.choice :for={row <- @act} row={row} />
          </div>
        </fieldset>

        <p :if={!can_add_access?(@form)} class="border-t border-neutral/50 px-5 py-4 text-sm text-base-content/70">
          You can remove access here. To add access, create a new key.
        </p>

        <div class="flex flex-wrap items-center justify-end gap-3 border-t border-neutral/50 px-5 py-4">
          <p :if={@form.error} id="api-key-error" role="alert" class="mr-auto text-sm text-error">{@form.error}</p>
          <button type="button" phx-click="close_key_form" phx-target={@myself} class="btn btn-ghost btn-sm">
            Cancel
          </button>
          <button type="submit" class="btn btn-primary btn-sm" phx-disable-with="Saving…">
            {if @form.client, do: "Save Changes", else: "Create Key"}
          </button>
        </div>
      </.form>
    </section>
    """
  end

  attr(:row, :map, required: true)

  defp choice(assigns) do
    ~H"""
    <label class={["flex gap-3", if(@row.locked?, do: "cursor-default", else: "cursor-pointer")]}>
      <input type="checkbox" name={"scopes[#{@row.scope}]"} value="true" checked={@row.checked?} disabled={@row.locked?}
        class="checkbox checkbox-primary checkbox-sm mt-0.5" />
      <.choice_text label={@row.label} description={@row.description} note={@row.note} />
    </label>
    """
  end

  attr(:label, :string, required: true)
  attr(:description, :string, required: true)
  attr(:note, :string, default: nil)

  defp choice_text(assigns) do
    ~H"""
    <span>
      <span class="block text-sm text-base-content">
        {@label} <span :if={@note} class="text-xs text-base-content/60">({@note})</span>
      </span>
      <span class="block text-xs text-base-content/60">{@description}</span>
    </span>
    """
  end

  # ========================================
  # Event Handlers
  # ========================================

  @impl true
  def handle_event("open_key_form", _, socket) do
    {:noreply, assign(socket, :key_form, new_form())}
  end

  def handle_event("close_key_form", _, socket) do
    {:noreply, assign(socket, :key_form, nil)}
  end

  def handle_event("change_key_form", params, %{assigns: %{key_form: %{} = form}} = socket) do
    {:noreply, assign(socket, :key_form, put_params(form, params))}
  end

  def handle_event("change_key_form", _params, socket), do: {:noreply, socket}

  def handle_event("select_all_access", _, %{assigns: %{key_form: %{} = form}} = socket) do
    form = if can_add_access?(form), do: select_all(form), else: form
    {:noreply, assign(socket, :key_form, form)}
  end

  def handle_event("select_all_access", _, socket), do: {:noreply, socket}

  def handle_event("edit_api_key", %{"id" => id}, socket) do
    tenant_id = socket.assigns.tenant.id

    case ApiClients.get_api_client(id, tenant_id) do
      nil ->
        {:noreply, notify_flash(socket, :error, "API key not found")}

      client ->
        {:noreply, assign(socket, :key_form, edit_form(client))}
    end
  end

  def handle_event(event, params, socket) when event in ["save_api_key", "delete_api_key"] do
    case UserManagement.authorize_tenant_admin(socket.assigns.tenant.id, socket.assigns[:actor]) do
      :ok ->
        mutate_api_key(event, params, socket)

      {:error, :forbidden} ->
        {:noreply, notify_flash(socket, :error, "Your current role cannot manage API keys")}
    end
  end

  def handle_event("dismiss_new_credentials", _, socket) do
    {:noreply, assign(socket, :new_credentials, nil)}
  end

  def handle_event("copy_to_clipboard", %{"text" => text}, socket) do
    {:noreply, push_event(socket, "copy_to_clipboard", %{text: text})}
  end

  # ========================================
  # Private Helpers
  # ========================================

  defp new_form do
    %{
      client: nil,
      access: "records",
      name: "",
      expires_at: "",
      scopes: ["finance:read"],
      error: nil
    }
  end

  defp edit_form(client) do
    %{
      client: client,
      access: if(client.profile != "legacy", do: access_for(client.scopes)),
      name: client.name,
      expires_at: format_datetime_local(client.expires_at),
      scopes: client.scopes,
      error: nil
    }
  end

  defp access_for(scopes) do
    cond do
      "finance:read" in scopes -> "records"
      "reports:summary" in scopes -> "totals"
      true -> "send_only"
    end
  end

  defp put_params(form, params) do
    chosen = for {scope, "true"} <- params["scopes"] || %{}, do: scope
    access = if form.client, do: form.access, else: known_access(params["access"], form)

    form = %{
      form
      | access: access,
        name: params["name"] || form.name,
        expires_at: params["expires_at"] || form.expires_at,
        error: nil
    }

    %{form | scopes: allowed_scopes(form, chosen)}
  end

  # Everything the form offers, which only "All records" covers on a new key.
  defp select_all(form) do
    form = if form.client, do: form, else: %{form | access: "records"}
    offered = offered(form)
    %{form | scopes: allowed_scopes(form, offered.see ++ offered.act), error: nil}
  end

  defp can_add_access?(%{client: client}), do: is_nil(client) or client.profile == "legacy"

  defp known_access(access, form),
    do: if(List.keymember?(@access, access, 0), do: access, else: form.access)

  # Keeps only what the form offers, plus what the choices bring with them.
  defp allowed_scopes(form, chosen) do
    offered = offered(form)
    kept = Enum.filter(offered.see ++ offered.act, &(&1 in chosen))
    kept = if "finance:write" in kept, do: kept -- @narrow_writes, else: kept

    kept =
      if "banking:apply_payment" in kept and "banking:read" in offered.see,
        do: ["banking:read" | kept],
        else: kept

    Enum.uniq(offered.always ++ kept)
  end

  defp offered(%{client: nil, access: access}), do: access(access)

  # Keys made before these choices existed can hold any combination of grants.
  defp offered(%{client: %{profile: "legacy"} = client}) do
    records = access("records")
    see = ["finance:read" | records.see]
    extra = client.scopes -- (see ++ records.act)
    # Only a key that can already change any record can approve through this route.
    actions = Enum.reject(records.act, &(&1 == "receivables:approve" and &1 not in client.scopes))
    %{always: [], see: see, act: actions ++ extra}
  end

  # Other keys can only lose access.
  defp offered(%{client: client, access: access}) do
    Map.new(access(access), fn {part, scopes} ->
      {part, Enum.filter(scopes, &(&1 in client.scopes))}
    end)
  end

  defp access(access), do: @access |> List.keyfind!(access, 0) |> elem(1)

  defp rows(form, part) do
    offered = offered(form)
    for scope <- offered[part], do: row(form, offered, scope)
  end

  defp row(form, offered, scope) do
    {_, _, label, description} = scope_def(scope)

    note =
      cond do
        scope in offered.always ->
          "always on"

        scope in @narrow_writes and "finance:write" in form.scopes ->
          "included in Change any record"

        scope == "banking:read" and "banking:apply_payment" in form.scopes ->
          "needed to match deposits"

        true ->
          nil
      end

    %{
      scope: scope,
      label: label,
      description: description,
      note: note,
      locked?: note != nil,
      checked?: note != nil or scope in form.scopes
    }
  end

  defp access_choices(%{client: nil}) do
    for {access, %{always: [scope]}} <- @access do
      {_, _, label, description} = scope_def(scope)

      if access == "send_only",
        do:
          {access, "Send only",
           "Can’t see your books. It can only send invoices and payments for you to approve."},
        else: {access, label, description}
    end
  end

  defp access_choices(%{access: access} = form) do
    Enum.filter(access_choices(%{form | client: nil}), &(elem(&1, 0) == access))
  end

  defp scope_def(scope), do: List.keyfind(@scope_defs, scope, 0, {scope, scope, scope, ""})
  defp short_name(scope), do: scope |> scope_def() |> elem(1)

  defp form_error(socket, params, message) do
    form =
      (socket.assigns.key_form || new_form()) |> put_params(params) |> Map.put(:error, message)

    {:noreply, assign(socket, :key_form, form)}
  end

  defp mutate_api_key("save_api_key", %{"client_id" => client_id} = params, socket) do
    tenant_id = socket.assigns.tenant.id
    name = String.trim(params["name"] || "")

    with {:ok, expires_at} <- parse_expires_at(params["expires_at"]),
         %{} = client <- ApiClients.get_api_client(client_id, tenant_id) do
      old_scopes = client.scopes
      scopes = put_params(edit_form(client), params).scopes

      case ApiClients.update_api_client(client, %{
             name: name,
             scopes: scopes,
             expires_at: expires_at
           }) do
        {:ok, updated} ->
          Backfill.Audit.log(tenant_id, %{
            actor_type: "user",
            actor_id: actor_id(socket),
            actor_label: actor_label(socket),
            action: "api_key.updated",
            resource_type: "api_client",
            resource_id: updated.id,
            summary: "Updated API key #{updated.name}",
            metadata: %{
              old_scopes: old_scopes,
              new_scopes: scopes,
              name: updated.name,
              expires_at: expires_at && DateTime.to_iso8601(expires_at)
            },
            ip_address: actor_ip(socket)
          })

          {:noreply,
           socket
           |> assign(:api_clients, ApiClients.list_for_tenant(tenant_id))
           |> assign(:key_form, nil)
           |> notify_flash(:success, "API key updated")}

        {:error, _changeset} ->
          form_error(socket, params, save_error(scopes))
      end
    else
      nil -> {:noreply, notify_flash(socket, :error, "API key not found")}
      :error -> form_error(socket, params, "Enter a valid expiration date and time.")
    end
  end

  defp mutate_api_key("save_api_key", params, socket) do
    tenant = socket.assigns.tenant
    tenant_id = tenant.id
    name = String.trim(params["name"] || "")

    form = put_params(new_form(), params)
    scopes = form.scopes

    token_data = ApiClients.generate_token()

    case parse_expires_at(params["expires_at"]) do
      {:ok, expires_at} ->
        attrs = %{
          name: name,
          profile: Profile.for_scopes(scopes),
          token_hash: token_data.token_hash,
          token_prefix: token_data.token_prefix,
          tenant_id: tenant_id,
          scopes: scopes
        }

        # Without an expiration the key gets the default of one year.
        attrs = if expires_at, do: Map.put(attrs, :expires_at, expires_at), else: attrs

        case ApiClients.create_api_client(attrs) do
          {:ok, client} ->
            Backfill.Audit.log(tenant_id, %{
              actor_type: "user",
              actor_id: actor_id(socket),
              actor_label: actor_label(socket),
              action: "api_key.created",
              resource_type: "api_client",
              resource_id: client.id,
              summary: "Created API key",
              metadata: %{
                profile: client.profile,
                scopes: scopes,
                token_prefix: token_data.token_prefix,
                expires_at: DateTime.to_iso8601(client.expires_at)
              },
              ip_address: actor_ip(socket)
            })

            {:noreply,
             socket
             |> assign(:new_credentials, %{token: token_data.token, scopes: scopes})
             |> assign(:api_clients, ApiClients.list_for_tenant(tenant_id))
             |> assign(:key_form, nil)
             |> notify_flash(:success, "API key created for #{tenant.name}")}

          {:error, _changeset} ->
            form_error(socket, params, save_error(scopes))
        end

      :error ->
        form_error(socket, params, "Enter a valid expiration date and time.")
    end
  end

  defp mutate_api_key("delete_api_key", %{"id" => id}, socket) do
    tenant_id = socket.assigns.tenant.id

    case ApiClients.get_api_client(id, tenant_id) do
      nil ->
        {:noreply, notify_flash(socket, :error, "API key not found")}

      client ->
        case ApiClients.delete_api_client(client) do
          {:ok, _} ->
            Backfill.Audit.log(tenant_id, %{
              actor_type: "user",
              actor_id: actor_id(socket),
              actor_label: actor_label(socket),
              action: "api_key.revoked",
              resource_type: "api_client",
              resource_id: id,
              summary: "Revoked API key #{client.name}",
              metadata: %{token_prefix: client.token_prefix, name: client.name},
              ip_address: actor_ip(socket)
            })

            {:noreply,
             socket
             |> assign(:api_clients, ApiClients.list_for_tenant(tenant_id))
             |> notify_flash(:success, "API key revoked")}

          {:error, _} ->
            {:noreply, notify_flash(socket, :error, "Failed to revoke API key")}
        end
    end
  end

  defp save_error([]), do: "Choose at least one thing this key can see or do."
  defp save_error(_scopes), do: "Check the name, expiration and access, then try again."

  defp notify_flash(socket, kind, msg) do
    send(self(), {:put_flash, kind, msg})
    socket
  end

  defp actor_id(%{assigns: %{actor: %Backfill.Actor{user: %{id: id}}}}), do: id
  defp actor_id(_), do: nil

  defp actor_label(%{assigns: %{actor: %Backfill.Actor{user: user}}}),
    do: user.name || user.email

  defp actor_label(_), do: nil

  defp actor_ip(%{assigns: %{actor: %Backfill.Actor{ip_address: ip}}}), do: ip
  defp actor_ip(_), do: nil

  defp load_api_clients(socket) do
    tenant = socket.assigns.tenant

    api_clients =
      if tenant do
        ApiClients.list_for_tenant(tenant.id)
      else
        []
      end

    socket
    |> assign(:api_clients, api_clients)
    |> assign_new(:new_credentials, fn -> nil end)
  end

  defp empty_state(assigns) do
    ~H"""
    <div class="bg-base-100 rounded-xl border border-dashed border-neutral/50 shadow-sm p-12 text-center">
      <.icon name={@icon} class="mx-auto h-12 w-12 text-base-content/30" />
      <h3 class="mt-4 text-sm font-medium text-base-content">{@title}</h3>
      <p class="mt-1 text-sm text-base-content/60">{@description}</p>
    </div>
    """
  end

  defp format_datetime(nil), do: "—"

  defp format_datetime(%DateTime{} = dt) do
    Calendar.strftime(dt, "%b %-d, %Y at %H:%M")
  end

  defp format_datetime(%NaiveDateTime{} = dt) do
    Calendar.strftime(dt, "%b %-d, %Y at %H:%M")
  end

  defp format_expiration(nil), do: "Never"
  defp format_expiration(datetime), do: format_datetime(datetime)

  defp format_datetime_local(nil), do: nil

  defp format_datetime_local(%DateTime{} = dt) do
    dt
    |> DateTime.to_naive()
    |> Calendar.strftime("%Y-%m-%dT%H:%M")
  end

  defp format_datetime_local(%NaiveDateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%dT%H:%M")
  end

  defp api_key_status(%{revoked_at: %DateTime{}}), do: "Revoked"
  defp api_key_status(%{revoked_at: %NaiveDateTime{}}), do: "Revoked"

  defp api_key_status(%{expires_at: expires_at}) when not is_nil(expires_at) do
    if DateTime.compare(to_datetime(expires_at), DateTime.utc_now()) == :gt do
      "Active"
    else
      "Expired"
    end
  end

  defp api_key_status(_client), do: "Active"

  defp api_key_status_class(client) do
    base = "badge badge-sm "

    case api_key_status(client) do
      "Active" -> base <> "badge-success"
      "Expired" -> base <> "badge-warning"
      "Revoked" -> base <> "badge-error"
    end
  end

  defp parse_expires_at(value) when value in [nil, ""], do: {:ok, nil}

  defp parse_expires_at(value) when is_binary(value) do
    case NaiveDateTime.from_iso8601(value <> ":00") do
      {:ok, naive} -> {:ok, DateTime.from_naive!(naive, "Etc/UTC")}
      {:error, _reason} -> :error
    end
  end

  defp parse_expires_at(_value), do: :error

  defp to_datetime(%DateTime{} = dt), do: dt
  defp to_datetime(%NaiveDateTime{} = dt), do: DateTime.from_naive!(dt, "Etc/UTC")
end
