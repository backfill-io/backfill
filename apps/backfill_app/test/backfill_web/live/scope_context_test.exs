# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.ScopeContextTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.{Banking, Ledger}
  alias BackfillWeb.BankAccountsLive.Data
  alias BackfillWeb.Live.ScopeContext
  alias Phoenix.LiveView.{Lifecycle, Socket}

  defmodule ScopedShell do
    use Phoenix.LiveView

    @impl true
    def mount(_params, %{"actor" => actor}, socket) do
      socket = assign(socket, actor: actor, current_tenant: actor.tenant, current_user: nil)
      {:cont, socket} = ScopeContext.on_mount(:inject_scope, %{}, %{}, socket)
      {:ok, socket}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <div :if={assigns[:shell_navigation] && @shell_navigation.ok?} id="bank-navigation">
        <span :for={bank <- @shell_navigation.result.bank_accounts} data-bank={bank.id}>{bank.name}</span>
        <span :for={account <- @shell_navigation.result.unlinked_gl_accounts} data-manual={account.id}>{account.name}</span>
      </div>
      """
    end
  end

  setup [:register_and_log_in_user]

  test "ledger and register mounts reject a missing actor, another tenant, and missing finance permission",
       context do
    alias Backfill.Actor
    alias BackfillWeb.Live.TenantPermission

    tenant = context.tenant

    for actor <- [
          nil,
          Actor.for_api_client(%{id: Ecto.UUID.generate()}, scopes: ["finance:read"]),
          Actor.for_api_client(tenant, scopes: [])
        ] do
      socket = %Socket{assigns: %{selected_tenant: tenant, actor: actor}}

      assert {:halt, %{redirected: {:redirect, %{to: "/"}}}} =
               TenantPermission.on_mount("finance:read", %{}, %{}, socket)
    end
  end

  test "disconnected scope initializes navigation without loading data", context do
    handler_id = {__MODULE__, make_ref()}
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:backfill, :repo, :query],
      fn _, _, _, pid ->
        if self() == pid,
          do: send(pid, :navigation_query)
      end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    previous = Application.get_env(:backfill_app, :primary_tenant_id)
    on_exit(fn -> Application.put_env(:backfill_app, :primary_tenant_id, previous) end)

    for primary_id <- [nil, context.tenant.id] do
      Application.put_env(:backfill_app, :primary_tenant_id, primary_id)
      {:cont, socket} = ScopeContext.on_mount(:inject_scope, %{}, %{}, socket(context, nil))

      assert socket.assigns.selected_tenant.id == context.tenant.id
      assert socket.assigns.user_tenants == []
      assert socket.assigns.notifications == []
      assert socket.assigns.bank_accounts == []
      assert socket.assigns.unlinked_gl_accounts == []
      refute_received :navigation_query
    end
  end

  test "single-tenant mount requires the actor's accepted membership in the primary tenant",
       context do
    previous = Application.fetch_env(:backfill_app, :primary_tenant_id)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:backfill_app, :primary_tenant_id, value)
        :error -> Application.delete_env(:backfill_app, :primary_tenant_id)
      end
    end)

    Application.put_env(:backfill_app, :primary_tenant_id, context.tenant.id)
    actor = context.conn.assigns.actor
    socket = socket(context, nil)

    for denied_actor <- [
          nil,
          %{actor | tenant_user: nil},
          %{actor | tenant_user: %{actor.tenant_user | invite_status: :pending}},
          %{actor | tenant_user: %{actor.tenant_user | tenant_id: Ecto.UUID.generate()}}
        ] do
      socket = Phoenix.Component.assign(socket, :actor, denied_actor)
      assert {:halt, denied} = ScopeContext.on_mount(:inject_scope, %{}, %{}, socket)
      assert {:redirect, %{to: "/log-in"}} = denied.redirected
      refute Map.has_key?(denied.assigns, :selected_tenant)
    end
  end

  test "sidebar and banking page use UUID links despite stale codes", context do
    %{tenant: tenant, conn: conn} = context

    [linked, manual, uncoded] =
      for {name, code} <- [{"Linked", "1000"}, {"Manual", "1001"}, {"Uncoded", nil}] do
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: Ecto.UUID.generate(),
            name: name,
            code: code,
            type: "asset",
            sub_type: "bank",
            active: true
          },
          tenant: tenant.id
        )
      end

    bank =
      Banking.create_bank_account!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          name: "Linked bank",
          institution_name: "Test Bank",
          account_type: "checking",
          currency: "USD",
          status: :active,
          gl_account_id: linked.id,
          gl_account_code: manual.code
        },
        tenant: tenant.id
      )

    {:ok, view, _html} = live(conn, "/ledger")
    render_async(view, 5_000)

    banking_socket = %Socket{
      assigns: %{__changed__: %{}, tenant: tenant, actor: conn.assigns.actor}
    }

    page_accounts = Data.load_bank_accounts(banking_socket).assigns.unlinked_gl_accounts

    assert Enum.map(page_accounts, & &1.id) == [manual.id, uncoded.id]

    for account <- [manual, uncoded] do
      assert has_element?(view, ~s(a[href="/ledger/accounts/#{account.id}?from=banking"]))
    end

    assert has_element?(view, ~s(a[href="/banking/#{bank.id}"]))
  end

  test "sidebar distinguishes a denied feed read from an empty or inactive feed list", context do
    %{tenant: tenant, conn: conn} = context

    [linked, manual] =
      for name <- ["Linked GL", "Manual GL"] do
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: Ash.UUID.generate(),
            name: name,
            type: "asset",
            sub_type: "bank",
            active: true
          },
          tenant: tenant.id
        )
      end

    shell = fn scopes ->
      actor = Backfill.Actor.for_api_client(tenant, scopes: scopes)
      {:ok, view, _} = live_isolated(conn, ScopedShell, session: %{"actor" => actor})
      render_async(view)
      assert has_element?(view, "#bank-navigation")
      view
    end

    empty_feeds = shell.(["banking:read", "finance:read"])
    assert has_element?(empty_feeds, "[data-manual='#{linked.id}']")
    assert has_element?(empty_feeds, "[data-manual='#{manual.id}']")

    feed =
      Banking.create_bank_account!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ash.UUID.generate(),
          name: "Linked bank",
          institution_name: "Bank",
          account_type: "checking",
          currency: "USD",
          status: :inactive,
          gl_account_id: linked.id
        },
        tenant: tenant.id
      )

    denied = shell.(["finance:read"])
    refute has_element?(denied, "[data-bank]")
    refute has_element?(denied, "[data-manual]")

    authorized = shell.(["banking:read", "finance:read"])
    refute has_element?(authorized, "[data-bank='#{feed.id}']")
    refute has_element?(authorized, "[data-manual='#{linked.id}']")
    assert has_element?(authorized, "[data-manual='#{manual.id}']")
  end

  defp socket(context, transport_pid) do
    %Socket{
      view: BackfillWeb.NotificationsLive,
      transport_pid: transport_pid,
      private: %{lifecycle: %Lifecycle{}},
      assigns: %{
        __changed__: %{},
        current_tenant: context.tenant,
        current_user: context.user,
        actor: context.conn.assigns.actor
      }
    }
  end
end
