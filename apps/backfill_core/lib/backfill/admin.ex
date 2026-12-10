# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Admin do
  @moduledoc """
  Context module for system admin operations.

  Provides cross-tenant queries for managing companies, users,
  and admin audit logging.
  """
  import Ecto.Query
  require Ash.Query
  require Logger

  alias Backfill.Accounts.Authentication
  alias Backfill.Accounts.User
  alias Backfill.Actor
  alias Backfill.Admin.AuditLog
  alias Backfill.Domains.Platform
  alias Backfill.Repo
  alias Backfill.Resources.{Tenant, TenantUser}
  alias Backfill.Tenants
  alias Backfill.UserManagement

  # --- Tenants ---

  @doc """
  Lists tenants with optional search. Returns {tenants, total_count}.
  """
  def list_tenants(opts \\ []) do
    search = Keyword.get(opts, :search)
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 25)

    base =
      Tenant
      |> Ash.Query.for_read(:read)
      |> Ash.Query.sort(inserted_at: :desc, id: :asc)

    base = if search && search != "", do: filter_tenant_search(base, search), else: base

    Repo.with_cross_tenant_lookup(fn ->
      total = Ash.count!(base)
      offset = min(max(page - 1, 0) * per_page, total)
      tenants = base |> Ash.Query.offset(offset) |> Ash.Query.limit(per_page) |> Ash.read!()
      {tenants, total}
    end)
  end

  defp filter_tenant_search(query, search) do
    like = "%#{String.downcase(search)}%"
    Ash.Query.filter(query, ilike(name, ^like) or ilike(slug, ^like))
  end

  @doc """
  Gets a single tenant by ID.
  """
  def get_tenant!(id) do
    Repo.with_cross_tenant_lookup(fn ->
      Ash.get!(Tenant, id)
    end)
  end

  @doc """
  Renames one company after checking the human administrator's current authority.

  The user row lock serializes this operation with privilege removal. The write
  actor is scoped to the target company for this name-only operation; no global
  policy bypass or changed session authority is exposed to the caller.
  """
  def rename_company(%Tenant{id: tenant_id}, name, %Actor{user: %{id: user_id}} = actor)
      when is_binary(name) and is_binary(user_id) do
    Repo.transact(fn ->
      case Repo.one(from(user in User, where: user.id == ^user_id, lock: "FOR UPDATE")) do
        %User{is_system_admin: true, deactivated_at: nil} = user ->
          rename_company_for_admin(tenant_id, name, %{actor | user: user})

        _ ->
          {:error, :forbidden}
      end
    end)
  end

  def rename_company(_tenant, _name, _actor), do: {:error, :forbidden}

  defp rename_company_for_admin(tenant_id, name, actor) do
    Repo.with_tenant(tenant_id, fn ->
      with {:ok, tenant} <-
             Platform.get_tenant(tenant_id, tenant: tenant_id, authorize?: false),
           scoped_actor = %{
             actor
             | tenant: tenant,
               tenant_user: nil,
               role: :admin,
               is_system_admin: false
           },
           {:ok, updated} <-
             Platform.update_tenant(tenant, %{name: name},
               tenant: tenant_id,
               actor: scoped_actor,
               authorize?: true
             ),
           {:ok, _log} <-
             log_action(
               actor.user.id,
               "company.update",
               "tenant",
               tenant_id,
               %{name: name},
               actor.ip_address
             ) do
        {:ok, updated}
      end
    end)
  end

  @doc """
  Provisions a new customer account and sends the initial admin invite.

  The invited user is created when they begin verified password setup.
  The tenant remains in onboarding so their first successful login routes them
  into the onboarding wizard.

  Pass the current system administrator as `:actor`. Trusted operator/test calls
  must explicitly pass `Backfill.Actor.system()`.
  """
  def provision_account(attrs, opts \\ []) do
    company_name = attrs[:company_name] || attrs["company_name"] || ""
    invite_email = attrs[:invite_email] || attrs["invite_email"] || ""

    params = %{
      company_name: String.trim(company_name),
      invite_email: invite_email |> String.trim() |> String.downcase()
    }

    with :ok <- validate_provision_account_params(params),
         :ok <- UserManagement.authorize_system_admin(opts[:actor]) do
      create_provisioned_tenant_and_invite(
        params,
        Tenants.unique_slugify(params.company_name),
        opts
      )
    end
  end

  defp validate_provision_account_params(%{company_name: "", invite_email: ""}) do
    {:error,
     {:invalid_params,
      %{
        "company_name" => "Company name is required",
        "invite_email" => "Invite email is required"
      }}}
  end

  defp validate_provision_account_params(%{company_name: "", invite_email: _}) do
    {:error, {:invalid_params, %{"company_name" => "Company name is required"}}}
  end

  defp validate_provision_account_params(%{company_name: _, invite_email: ""}) do
    {:error, {:invalid_params, %{"invite_email" => "Invite email is required"}}}
  end

  defp validate_provision_account_params(%{invite_email: invite_email}) do
    if String.match?(invite_email, ~r/^[^\s@]+@[^\s@]+\.[^\s@]+$/) do
      :ok
    else
      {:error, {:invalid_params, %{"invite_email" => "Enter a valid email address"}}}
    end
  end

  defp create_provisioned_tenant(company_name, slug, invite_email) do
    Tenants.create_tenant(%{
      name: company_name,
      slug: slug,
      email: invite_email,
      onboarding_step: :welcome
    })
  end

  defp create_provisioned_tenant_and_invite(params, slug, opts) do
    with {:ok, tenant} <-
           create_provisioned_tenant(
             params.company_name,
             slug,
             params.invite_email
           ) do
      case UserManagement.invite_user(
             tenant,
             params.invite_email,
             role: :admin,
             actor: opts[:actor],
             notify_inviter?: false,
             invite_redirect_url: opts[:invite_redirect_url]
           ) do
        {:ok, tenant_user} ->
          {:ok, %{tenant: tenant, tenant_user: tenant_user}}

        {:error, _reason} = error ->
          cleanup_tenant(tenant)
          error
      end
    end
  end

  defp cleanup_tenant(tenant) do
    case Tenants.delete_tenant(tenant) do
      {:ok, _tenant} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to clean up provisioned tenant: #{inspect(reason)}")
    end
  end

  @doc """
  Lists pending tenant invitations across all companies.
  """
  def list_pending_invites(opts \\ []) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 25)
    offset = (page - 1) * per_page

    base =
      from(tu in "tenant_users",
        join: t in "tenants",
        on: tu.tenant_id == t.id,
        where: tu.invite_status == "pending"
      )

    Repo.with_cross_tenant_lookup(fn ->
      total = Repo.aggregate(base, :count)

      invites =
        base
        |> order_by([tu, _t], desc: tu.inserted_at)
        |> limit(^per_page)
        |> offset(^offset)
        |> select([tu, t], %{
          id: type(tu.id, :binary_id),
          tenant_id: type(tu.tenant_id, :binary_id),
          tenant_name: t.name,
          tenant_slug: t.slug,
          invited_email: tu.invited_email,
          role: tu.role,
          inserted_at: tu.inserted_at
        })
        |> Repo.all()
        |> Enum.map(fn invite -> %{invite | role: parse_atom(invite.role)} end)

      {invites, total}
    end)
  end

  @doc """
  Removes the pending local membership.
  """
  def revoke_pending_invite(invite_id) do
    case get_pending_invite(invite_id) do
      nil ->
        {:error, :not_found}

      invite ->
        with {:ok, tenant_user} <-
               Platform.get_tenant_user(invite.id,
                 tenant: invite.tenant_id,
                 authorize?: false
               ),
             :ok <-
               Platform.destroy_tenant_user(tenant_user,
                 tenant: invite.tenant_id,
                 authorize?: false
               ) do
          {:ok, invite}
        end
    end
  end

  defp get_pending_invite(invite_id) do
    case Ecto.UUID.cast(invite_id) do
      {:ok, invite_id} ->
        Repo.with_cross_tenant_lookup(fn ->
          from(tu in "tenant_users",
            where: tu.id == type(^invite_id, :binary_id) and tu.invite_status == "pending",
            select: %{
              id: type(tu.id, :binary_id),
              tenant_id: type(tu.tenant_id, :binary_id),
              invited_email: tu.invited_email
            }
          )
          |> Repo.one()
        end)

      :error ->
        nil
    end
  end

  @doc """
  Returns the count of users in a tenant.
  """
  def tenant_user_count(tenant_id) do
    TenantUser
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.count!(tenant: tenant_id)
  end

  @doc """
  Lists tenant_users for a given tenant (with user data via Ecto join).
  """
  def list_tenant_members(tenant_id) do
    Repo.with_tenant(tenant_id, fn ->
      from(tu in "tenant_users",
        left_join: u in "users",
        on: tu.user_id == u.id,
        where: tu.tenant_id == type(^tenant_id, :binary_id),
        select: %{
          id: type(tu.id, :binary_id),
          user_id: type(tu.user_id, :binary_id),
          email: u.email,
          first_name: u.first_name,
          last_name: u.last_name,
          role: tu.role,
          invite_status: tu.invite_status,
          invited_email: tu.invited_email
        },
        order_by: [asc: fragment("COALESCE(?, ?)", u.email, tu.invited_email)]
      )
      |> Repo.all()
      |> Enum.map(fn row ->
        %{row | role: parse_atom(row.role), invite_status: parse_atom(row.invite_status)}
      end)
    end)
  end

  # --- Users ---

  @doc """
  Lists users with search, filters, and pagination. Returns {users, total_count}.
  """
  def list_users(opts \\ []) do
    search = Keyword.get(opts, :search)
    system_admin_filter = Keyword.get(opts, :system_admin)
    status_filter = Keyword.get(opts, :status)
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 25)

    # Build base user query with filters (no join yet, for clean counting)
    base_query = from(u in User, order_by: [desc: u.inserted_at])

    base_query =
      if search && search != "", do: filter_user_search(base_query, search), else: base_query

    base_query =
      case system_admin_filter do
        "yes" -> where(base_query, [u], u.is_system_admin == true)
        "no" -> where(base_query, [u], u.is_system_admin == false)
        _ -> base_query
      end

    base_query =
      case status_filter do
        "active" -> where(base_query, [u], is_nil(u.deactivated_at))
        "deactivated" -> where(base_query, [u], not is_nil(u.deactivated_at))
        _ -> base_query
      end

    total = Repo.aggregate(base_query, :count)
    offset = (page - 1) * per_page

    users =
      base_query
      |> limit(^per_page)
      |> offset(^offset)
      |> Repo.all()

    # Batch-fetch company counts for the page of users
    user_ids = Enum.map(users, & &1.id)

    counts =
      if user_ids != [] do
        Repo.with_cross_tenant_lookup(fn ->
          from(tu in "tenant_users",
            where: tu.user_id in type(^user_ids, {:array, :binary_id}),
            group_by: tu.user_id,
            select: {type(tu.user_id, :binary_id), count(tu.id)}
          )
          |> Repo.all()
          |> Map.new()
        end)
      else
        %{}
      end

    results =
      Enum.map(users, fn user ->
        %{user: user, company_count: Map.get(counts, user.id, 0)}
      end)

    {results, total}
  end

  defp filter_user_search(query, search) do
    like = "%#{String.downcase(search)}%"

    where(
      query,
      [u],
      ilike(u.email, ^like) or ilike(u.first_name, ^like) or ilike(u.last_name, ^like)
    )
  end

  @doc """
  Gets a user by ID with their tenant memberships.
  """
  def get_user!(id) do
    user = Repo.get!(User, id) |> Repo.preload(tenant_users: [])
    user
  end

  @doc """
  Gets user memberships (tenants they belong to) with tenant names.
  """
  def get_user_memberships(user_id) do
    Repo.with_cross_tenant_lookup(fn ->
      from(tu in "tenant_users",
        join: t in "tenants",
        on: tu.tenant_id == t.id,
        where: tu.user_id == type(^user_id, :binary_id),
        select: %{
          tenant_user_id: type(tu.id, :binary_id),
          tenant_id: type(tu.tenant_id, :binary_id),
          tenant_name: t.name,
          tenant_slug: t.slug,
          role: tu.role,
          invite_status: tu.invite_status
        },
        order_by: [asc: t.name]
      )
      |> Repo.all()
      |> Enum.map(fn row ->
        %{row | role: parse_atom(row.role), invite_status: parse_atom(row.invite_status)}
      end)
    end)
  end

  @doc """
  Toggles the is_system_admin flag on a user and invalidates cached session authority.
  """
  def toggle_system_admin(%Backfill.Accounts.User{} = user, value) when is_boolean(value) do
    result =
      Repo.transact(fn ->
        current = Repo.one!(from(u in User, where: u.id == ^user.id, lock: "FOR UPDATE"))

        with {:ok, updated} <-
               current |> Ecto.Changeset.change(is_system_admin: value) |> Repo.update() do
          {:ok, {updated, current.is_system_admin != value}}
        end
      end)

    case result do
      {:ok, {updated, changed?}} ->
        if changed?, do: Authentication.revoke_user_sessions(updated)
        {:ok, updated}

      error ->
        error
    end
  end

  @doc """
  Deactivates a user by setting deactivated_at.

  Broadcasts a `:user_deactivated` event to disconnect any active LiveView sessions.
  """
  def deactivate_user(%Backfill.Accounts.User{} = user) do
    case user
         |> Ecto.Changeset.change(deactivated_at: DateTime.utc_now())
         |> Repo.update() do
      {:ok, user} = result ->
        Authentication.revoke_user_sessions(user)
        Phoenix.PubSub.broadcast(Backfill.PubSub, "user:#{user.id}", {:user_deactivated, user.id})
        result

      error ->
        error
    end
  end

  @doc """
  Reactivates a user by clearing deactivated_at.
  """
  def reactivate_user(%Backfill.Accounts.User{} = user) do
    user
    |> Ecto.Changeset.change(deactivated_at: nil)
    |> Repo.update()
  end

  # --- Audit Log ---

  @doc """
  Logs an admin action.
  """
  def log_action(actor_id, action, target_type, target_id, metadata \\ %{}, ip_address \\ nil) do
    %AuditLog{
      actor_id: actor_id,
      action: action,
      target_type: target_type,
      target_id: to_string(target_id),
      metadata: metadata || %{},
      ip_address: ip_address,
      inserted_at: DateTime.utc_now()
    }
    |> Repo.insert()
  end

  @doc """
  Lists audit logs with pagination and optional filters. Returns {logs, total_count}.
  """
  def list_audit_logs(opts \\ []) do
    action_filter = Keyword.get(opts, :action)
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 50)

    query =
      from(l in AuditLog,
        left_join: u in User,
        on: l.actor_id == u.id,
        select: %{
          id: l.id,
          action: l.action,
          target_type: l.target_type,
          target_id: l.target_id,
          metadata: l.metadata,
          ip_address: l.ip_address,
          inserted_at: l.inserted_at,
          actor_email: coalesce(u.email, "Deleted account")
        },
        order_by: [desc: l.inserted_at]
      )

    query =
      if action_filter && action_filter != "",
        do: where(query, [l], l.action == ^action_filter),
        else: query

    total = Repo.aggregate(from(sub in subquery(query), select: count()), :count)
    offset = (page - 1) * per_page

    logs =
      query
      |> limit(^per_page)
      |> offset(^offset)
      |> Repo.all()

    {logs, total}
  end

  # --- Notifications ---

  @doc """
  Lists notifications across all tenants with search, filters, and pagination.
  Batched notifications (same batch_id in metadata) are collapsed into a single row.
  Returns {notifications, total_count}.
  """
  def list_notifications(opts \\ []) do
    search = Keyword.get(opts, :search)
    type_filter = Keyword.get(opts, :type)
    severity_filter = Keyword.get(opts, :severity)
    tenant_filter = Keyword.get(opts, :tenant_id)
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 25)

    # Query all notifications with joins
    base =
      from(n in "notifications",
        left_join: t in "tenants",
        on: n.tenant_id == t.id,
        left_join: u in "users",
        on: n.user_id == u.id,
        select: %{
          id: type(n.id, :binary_id),
          tenant_id: type(n.tenant_id, :binary_id),
          user_id: type(n.user_id, :binary_id),
          type: n.type,
          title: n.title,
          body: n.body,
          severity: n.severity,
          read_at: n.read_at,
          link: n.link,
          metadata: n.metadata,
          inserted_at: n.inserted_at,
          tenant_name: t.name,
          user_email: u.email
        },
        order_by: [desc: n.inserted_at]
      )

    base =
      if search && search != "" do
        like = "%#{String.downcase(search)}%"
        where(base, [n], ilike(n.title, ^like) or ilike(n.body, ^like))
      else
        base
      end

    base =
      if type_filter && type_filter != "",
        do: where(base, [n], n.type == ^type_filter),
        else: base

    base =
      if severity_filter && severity_filter != "",
        do: where(base, [n], n.severity == ^severity_filter),
        else: base

    base =
      if tenant_filter && tenant_filter != "",
        do: where(base, [n], n.tenant_id == type(^tenant_filter, :binary_id)),
        else: base

    all = Repo.with_cross_tenant_lookup(fn -> Repo.all(base) end)

    # Collapse batched notifications into a single row
    {batched, unbatched} =
      Enum.split_with(all, fn n ->
        is_map(n.metadata) and is_binary(n.metadata["batch_id"])
      end)

    batch_rows =
      batched
      |> Enum.group_by(& &1.metadata["batch_id"])
      |> Enum.map(fn {batch_id, items} ->
        first = hd(items)
        tenant_count = length(items)
        read_count = Enum.count(items, & &1.read_at)

        %{
          id: first.id,
          batch_id: batch_id,
          type: first.type,
          title: first.title,
          body: first.body,
          severity: first.severity,
          link: first.link,
          metadata: first.metadata,
          inserted_at: first.inserted_at,
          # Summary fields for list display
          tenant_name: "#{tenant_count} tenants",
          user_email: first.user_email || "All users",
          read_at: nil,
          read_summary: "#{read_count}/#{tenant_count} read",
          tenant_count: tenant_count
        }
      end)

    unbatched_rows =
      Enum.map(unbatched, fn n ->
        Map.merge(n, %{batch_id: nil, read_summary: nil, tenant_count: 1})
      end)

    # Merge and sort by inserted_at desc
    merged =
      (batch_rows ++ unbatched_rows)
      |> Enum.sort_by(& &1.inserted_at, {:desc, NaiveDateTime})

    total = length(merged)
    offset = (page - 1) * per_page
    notifications = merged |> Enum.drop(offset) |> Enum.take(per_page)

    {notifications, total}
  end

  @doc """
  Gets a single notification by ID (cross-tenant).
  If the notification is part of a batch, also returns sibling delivery info.
  """
  def get_notification!(id) do
    notification =
      Repo.with_cross_tenant_lookup(fn ->
        from(n in "notifications",
          left_join: t in "tenants",
          on: n.tenant_id == t.id,
          left_join: u in "users",
          on: n.user_id == u.id,
          where: n.id == type(^id, :binary_id),
          select: %{
            id: type(n.id, :binary_id),
            tenant_id: type(n.tenant_id, :binary_id),
            user_id: type(n.user_id, :binary_id),
            type: n.type,
            title: n.title,
            body: n.body,
            severity: n.severity,
            read_at: n.read_at,
            link: n.link,
            metadata: n.metadata,
            inserted_at: n.inserted_at,
            tenant_name: t.name,
            user_email: u.email
          }
        )
        |> Repo.one!()
      end)

    batch_id = is_map(notification.metadata) && notification.metadata["batch_id"]

    deliveries =
      if batch_id do
        Repo.with_cross_tenant_lookup(fn ->
          from(n in "notifications",
            left_join: t in "tenants",
            on: n.tenant_id == t.id,
            where: fragment("?->>'batch_id' = ?", n.metadata, ^batch_id),
            select: %{
              id: type(n.id, :binary_id),
              tenant_id: type(n.tenant_id, :binary_id),
              tenant_name: t.name,
              read_at: n.read_at
            },
            order_by: [asc: t.name]
          )
          |> Repo.all()
        end)
      else
        []
      end

    Map.put(notification, :deliveries, deliveries)
  end

  @doc """
  Sends admin-initiated notifications. When tenant_ids is a list, stamps
  all notifications with a shared batch_id for grouping.
  """
  def send_notification(tenant_ids, attrs) when is_list(tenant_ids) do
    batch_id = Ecto.UUID.generate()

    attrs =
      Map.update(attrs, :metadata, %{"batch_id" => batch_id}, fn meta ->
        Map.put(meta || %{}, "batch_id", batch_id)
      end)

    results = Enum.map(tenant_ids, &Backfill.Notifications.notify!(&1, attrs))
    failures = Enum.filter(results, &match?({:error, _}, &1))

    if failures == [],
      do: {:ok, length(tenant_ids)},
      else: {:error, "#{length(failures)} of #{length(tenant_ids)} failed"}
  end

  def send_notification(tenant_id, attrs) do
    Backfill.Notifications.notify!(tenant_id, attrs)
  end

  # --- Stats ---

  @doc """
  Returns dashboard stats for the admin panel.
  """
  def dashboard_stats do
    {tenants, notification_total, notifications_last_24h} =
      Repo.with_cross_tenant_lookup(fn ->
        tenants = Ash.read!(Tenant)

        notification_total =
          Repo.aggregate(from(n in "notifications", select: count()), :count)

        one_day_ago = DateTime.add(DateTime.utc_now(), -86_400)

        notifications_last_24h =
          Repo.aggregate(
            from(n in "notifications", where: n.inserted_at >= ^one_day_ago, select: count()),
            :count
          )

        {tenants, notification_total, notifications_last_24h}
      end)

    users = Repo.all(User)

    %{
      total_companies: length(tenants),
      total_users: length(users),
      system_admin_count: Enum.count(users, & &1.is_system_admin),
      total_notifications: notification_total,
      notifications_last_24h: notifications_last_24h
    }
  end

  defp parse_atom(val) when is_atom(val), do: val
  defp parse_atom(val) when is_binary(val), do: String.to_existing_atom(val)
  defp parse_atom(nil), do: nil
end
