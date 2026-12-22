# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsLive.ApiKeysTab do
  use BackfillWeb, :live_component

  alias Backfill.ApiClients
  alias Backfill.UserManagement

  import BackfillWeb.CoreComponents, only: [icon: 1]
  import BackfillWeb.SettingsLive, only: [settings_card: 1]
  import BackfillWeb.Components.Modal, only: [modal: 1]

  @scope_defs [
    {"reports:summary", "Private report totals",
     "Fixed metrics across reporting periods. No account names, IDs or exports of raw records."},
    {"finance:activity", "Private activity",
     "Allow amounts, dates, currencies and status for invoices, payments, journals and pending bank rows."},
    {"receivables:approve", "Approve pending invoices",
     "Requires operator and financial read access. Confirm the reviewed revision."},
    {"finance:read", "Financial data (read)",
     "Read invoices, customers, accounts, and other entities"},
    {"banking:read", "Linked bank accounts (read)",
     "View linked bank accounts, balances and ledger mappings for deposit review."},
    {"receivables:write", "Customer invoices and payments",
     "Requires financial read access. Create and submit drafts, attach PDFs, post where allowed and record allocated payments."},
    {"journals:create", "Manual journals",
     "Requires financial read access. Create and optionally post a new journal entry."},
    {"banking:categorize", "Bank categorization",
     "Requires financial read access. Assign expense accounts to uncategorized pending withdrawals."},
    {"banking:apply_payment", "Apply invoice deposits",
     "Requires financial and linked bank account read access. Apply one pending USD deposit to one approved, unpaid invoice in full."},
    {"finance:write", "Financial data (write)",
     "Broad access to create, modify and delete financial records, including journal entries."},
    {"proposals:write", "Proposals for review",
     "Submit issued invoices and payments for human review and check their status. This permission cannot approve or post them."},
    {"reports:read", "Reports", "Access profit & loss, balance sheet, and other reports"}
  ]

  @scopes Enum.map(@scope_defs, &elem(&1, 0))
  @scope_labels Map.new(@scopes, &{&1, &1})

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:tenant, assigns.tenant)
      |> assign(:actor, assigns[:actor])
      |> assign_new(:scope_defs, fn -> @scope_defs end)
      |> assign_new(:editing_client, fn -> nil end)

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
    <div class="space-y-6">
      <div class="flex items-center justify-between">
        <div>
          <h2 class="text-lg font-semibold text-base-content">API Keys</h2>
          <p class="text-sm text-base-content/60">
            Manage API credentials for programmatic access.
          </p>
        </div>
        <button
          phx-click="open_key_modal"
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
                Scopes: {format_scope_list(@new_credentials[:scopes] || [])}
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
                  Scopes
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
                    <div class="text-xs text-base-content/60">{client.profile}</div>
                  </td>
                  <td class="px-4 py-3">
                    <div class="flex flex-wrap gap-1">
                      <%= if Enum.empty?(client.scopes) do %>
                        <span class="badge badge-ghost badge-sm">none</span>
                      <% else %>
                        <%= for scope <- client.scopes do %>
                          <span class="badge badge-ghost badge-sm">
                            {scope}
                          </span>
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

      <%= if @editing_client do %>
        <.modal
          title={if @editing_client == :new, do: "Create API Key", else: "Edit API Key"}
          on_close="close_key_modal"
          size="md"
          id="api-key-modal"
          phx_target={@myself}
        >
          <.form for={%{}} phx-submit="save_api_key" phx-target={@myself} id="api-key-form">
            <%= if @editing_client != :new do %>
              <input type="hidden" name="client_id" value={@editing_client.id} />
            <% end %>
            <div class="space-y-4">
              <div>
                <label class="block text-sm font-medium text-base-content mb-1">Name</label>
                <input
                  type="text"
                  name="name"
                  value={if @editing_client != :new, do: @editing_client.name, else: ""}
                  placeholder="e.g. CI Deploy Key"
                  required
                  class="input input-bordered w-full"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content mb-1">
                  Expiration
                </label>
                <input
                  type="datetime-local"
                  name="expires_at"
                  value={
                    if @editing_client != :new,
                      do: format_datetime_local(@editing_client.expires_at),
                      else: ""
                  }
                  class="input input-bordered w-full"
                />
              </div>
              <div>
                <label for="key-purpose" class="block text-sm font-medium mb-1">Key purpose</label>
                <%= if @editing_client == :new do %>
                  <select name="profile" id="key-purpose" class="select select-bordered w-full">
                    <option value="private_agent">Private agent · report totals with optional activity or proposals</option>
                    <option value="detailed_agent">Detailed agent · financial read with optional reports, banking or proposals</option>
                    <option value="submission">Submission only · proposals for review</option>
                    <option value="operator">Operator · financial read and selected bookkeeping commands</option>
                    <option value="legacy">Compatibility · general API access with editable permissions</option>
                  </select>
                <% else %>
                  <div id="key-purpose">{@editing_client.profile}</div>
                <% end %>
                <p class="mt-1 text-xs text-base-content/60">
                  Purpose-specific keys can only lose permissions. Create a replacement to expand access.
                  Only a signed-in human can execute proposals.
                </p>
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content mb-2">Permissions</label>
                <div class="space-y-1 rounded-lg border border-neutral/50 divide-y divide-neutral/50">
                  <%= for {scope, label, description} <- @scope_defs do %>
                    <label class="flex items-center justify-between p-3 cursor-pointer">
                      <div>
                        <div class="text-sm font-medium text-base-content">{label}</div>
                        <div class="text-xs text-base-content/60">{description}</div>
                      </div>
                      <input
                        type="checkbox"
                        name={"scopes[#{scope}]"}
                        value="true"
                        checked={@editing_client != :new and scope in @editing_client.scopes}
                        class="toggle toggle-primary toggle-sm"
                      />
                    </label>
                  <% end %>
                </div>
              </div>
            </div>
          </.form>
          <:footer>
            <button
              type="button"
              phx-click="close_key_modal"
              phx-target={@myself}
              class="btn btn-ghost btn-sm"
            >
              Cancel
            </button>
            <button type="submit" form="api-key-form" class="btn btn-primary btn-sm">
              {if @editing_client == :new, do: "Create Key", else: "Save Changes"}
            </button>
          </:footer>
        </.modal>
      <% end %>
    </div>
    """
  end

  # ========================================
  # Event Handlers
  # ========================================

  @impl true
  def handle_event("open_key_modal", _, socket) do
    {:noreply, assign(socket, :editing_client, :new)}
  end

  def handle_event("close_key_modal", _, socket) do
    {:noreply, assign(socket, :editing_client, nil)}
  end

  def handle_event("edit_api_key", %{"id" => id}, socket) do
    tenant_id = socket.assigns.tenant.id

    case ApiClients.get_api_client(id, tenant_id) do
      nil ->
        {:noreply, notify_flash(socket, :error, "API key not found")}

      client ->
        {:noreply, assign(socket, :editing_client, client)}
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

  defp mutate_api_key("save_api_key", %{"client_id" => client_id} = params, socket) do
    tenant_id = socket.assigns.tenant.id
    name = String.trim(params["name"] || "")

    scopes =
      @scopes
      |> Enum.filter(fn scope -> get_in(params, ["scopes", scope]) == "true" end)

    with {:ok, expires_at} <- parse_expires_at(params["expires_at"]),
         %{} = client <- ApiClients.get_api_client(client_id, tenant_id) do
      old_scopes = client.scopes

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
           |> assign(:editing_client, nil)
           |> notify_flash(:success, "API key updated")}

        {:error, _changeset} ->
          {:noreply,
           notify_flash(socket, :error, "Check permissions. Issue a new key to expand access.")}
      end
    else
      nil -> {:noreply, notify_flash(socket, :error, "API key not found")}
      :error -> {:noreply, notify_flash(socket, :error, "Invalid expiration")}
    end
  end

  defp mutate_api_key("save_api_key", params, socket) do
    tenant = socket.assigns.tenant
    tenant_id = tenant.id
    name = String.trim(params["name"] || "")

    scopes =
      @scopes
      |> Enum.filter(fn scope -> get_in(params, ["scopes", scope]) == "true" end)

    token_data = ApiClients.generate_token()

    case parse_expires_at(params["expires_at"]) do
      {:ok, expires_at} ->
        case ApiClients.create_api_client(%{
               name: name,
               profile: params["profile"] || "legacy",
               token_hash: token_data.token_hash,
               token_prefix: token_data.token_prefix,
               tenant_id: tenant_id,
               scopes: scopes,
               expires_at: expires_at
             }) do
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
                expires_at: expires_at && DateTime.to_iso8601(expires_at)
              },
              ip_address: actor_ip(socket)
            })

            {:noreply,
             socket
             |> assign(:new_credentials, %{token: token_data.token, scopes: scopes})
             |> assign(:api_clients, ApiClients.list_for_tenant(tenant_id))
             |> assign(:editing_client, nil)
             |> notify_flash(:success, "API key created for #{tenant.name}")}

          {:error, _changeset} ->
            {:noreply,
             notify_flash(
               socket,
               :error,
               "Check the key purpose, permissions, name and expiration."
             )}
        end

      :error ->
        {:noreply, notify_flash(socket, :error, "Invalid expiration")}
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

  defp format_scope_list([]), do: "none"

  defp format_scope_list(scopes) do
    Enum.map_join(scopes, ", ", fn scope -> Map.get(@scope_labels, scope, scope) end)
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
