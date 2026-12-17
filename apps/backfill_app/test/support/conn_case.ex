# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ConnCase do
  @moduledoc """
  Sets up a test connection and SQL sandbox for controller tests.
  API tests use the API host and validate real responses against OpenAPI.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use BackfillWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  alias Backfill.Accounts
  alias Backfill.Accounts.Authentication

  using do
    quote do
      use BackfillWeb, :verified_routes

      # VerifiedRoutes sets @endpoint, so select the contract wrapper afterwards.
      @endpoint if String.contains?(Atom.to_string(__MODULE__), ".Api."),
                  do: BackfillWeb.OpenAPIContract,
                  else: BackfillWeb.Endpoint

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest, except: [build_conn: 0, build_conn: 3, recycle: 1, recycle: 2]
      import BackfillWeb.ConnCase
    end
  end

  setup tags do
    Backfill.DataCase.setup_sandbox(tags)
    default_host = default_host(tags)
    Process.put(:conn_case_default_host, default_host)

    on_exit(fn ->
      Process.delete(:conn_case_default_host)
    end)

    conn =
      Phoenix.ConnTest.build_conn()
      |> Map.put(:host, default_host)

    # Ensure secret_key_base is available for session signing in tests
    conn =
      Map.put(
        conn,
        :secret_key_base,
        Application.get_env(:backfill_web, BackfillWeb.Endpoint)[:secret_key_base]
      )

    {:ok, conn: conn}
  end

  defp default_host(%{module: module}) do
    module_name = Atom.to_string(module)

    cond do
      String.contains?(module_name, ".Api.") -> "api.localhost"
      String.ends_with?(module_name, "WebhookControllerTest") -> "api.localhost"
      true -> "www.example.com"
    end
  end

  @doc """
  Recycles a test connection while preserving the host selected for the test module.
  """
  def recycle(conn, headers \\ ~w(accept accept-language authorization)) do
    conn
    |> Phoenix.ConnTest.recycle(headers)
    |> Map.put(:host, conn.host)
  end

  @doc """
  Builds a fresh test connection with the default host selected for the test module.
  """
  def build_conn do
    Phoenix.ConnTest.build_conn()
    |> Map.put(:host, Process.get(:conn_case_default_host, "www.example.com"))
  end

  def build_conn(method, path, params_or_body) do
    method
    |> Phoenix.ConnTest.build_conn(path, params_or_body)
    |> Map.put(:host, Process.get(:conn_case_default_host, "www.example.com"))
  end

  @doc """
  Setup helper that registers and logs in users.

      setup :register_and_log_in_user

  It stores an updated connection and a registered user in the
  test context.
  """
  def register_and_log_in_user(%{conn: conn}, opts \\ []) do
    {user, tenant, tenant_user} = Backfill.AccountsFixtures.user_with_tenant_fixture()
    scope = Accounts.Scope.for_user(user)

    %{
      conn: log_in_user(conn, user, tenant, tenant_user, opts),
      user: user,
      scope: scope,
      tenant: tenant,
      tenant_user: tenant_user
    }
  end

  @doc """
  Logs the given `user` into the `conn` by setting auth assigns directly.

  Uses the compile-time test session shortcut and native authentication assigns.
  Pass `native_session: true` to exercise session verification at event time.

  It returns an updated `conn`.
  """
  def log_in_user(conn, user, tenant \\ nil, tenant_user \\ nil, opts \\ []) do
    # If tenant/tenant_user not provided, load them
    {tenant, tenant_user} = ensure_tenant_context(user, tenant, tenant_user)
    tenant_id = if tenant, do: tenant.id, else: nil

    secret_key = Application.get_env(:backfill_web, BackfillWeb.Endpoint)[:secret_key_base]
    conn = Map.put(conn, :secret_key_base, secret_key)

    actor =
      if user && tenant && tenant_user,
        do: Backfill.Actor.new(user, tenant, tenant_user),
        else: nil

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> put_login_session(user, opts)
    |> Plug.Conn.put_session(:current_tenant_id, tenant_id)
    # Match the native authentication assigns
    |> Plug.Conn.assign(:current_user, user)
    |> Plug.Conn.assign(:current_tenant_id, tenant_id)
    |> Plug.Conn.assign(:current_tenant, tenant)
    |> Plug.Conn.assign(:current_tenant_user, tenant_user)
    |> Plug.Conn.assign(:actor, actor)
    |> Plug.Conn.assign(:is_admin, tenant_user && tenant_user.role == :admin)
  end

  defp put_login_session(conn, user, opts) do
    if opts[:native_session] do
      conn
      |> Plug.Conn.delete_session(:current_user_id)
      |> Plug.Conn.put_session(:user_token, Authentication.generate_session_token(user))
    else
      Plug.Conn.put_session(conn, :current_user_id, user.id)
    end
  end

  defp ensure_tenant_context(_user, tenant, tenant_user)
       when not is_nil(tenant) and not is_nil(tenant_user) do
    {tenant, tenant_user}
  end

  defp ensure_tenant_context(user, tenant, _tenant_user) do
    case Authentication.session_context(user, tenant && tenant.id) do
      {:ok, _user, tenant, membership} -> {tenant, membership}
      :error -> {nil, nil}
    end
  end

  @doc """
  Sets the tenant in session for tenant-scoped routes.

  Use this in test setup for tests that access tenant-scoped URLs.

      setup [:register_and_log_in_user]

      setup %{conn: conn} do
        tenant = ensure_demo_tenants!() |> List.first()
        {:ok, conn: put_tenant_in_session(conn, tenant), tenant: tenant}
      end
  """
  def put_tenant_in_session(conn, tenant) do
    Plug.Conn.put_session(conn, :tenant_id, tenant.id)
  end
end
