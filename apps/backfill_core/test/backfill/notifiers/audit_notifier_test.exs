# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Notifiers.AuditNotifierTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Notifiers.AuditNotifier

  setup do
    {user, tenant, tenant_user, actor} = Backfill.AccountsFixtures.admin_fixture()
    Backfill.Repo.put_tenant(tenant.id)
    on_exit(fn -> Backfill.Repo.clear_tenant() end)

    {:ok, user: user, tenant: tenant, tenant_user: tenant_user, actor: actor}
  end

  # ============================================================================
  # Actor Attribution
  # ============================================================================

  describe "actor attribution" do
    test "extracts user actor with email label", %{tenant: tenant, actor: actor, user: user} do
      notification = build_notification(tenant, :create, actor: actor)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["actor_type"] == "user"
      assert job.args["actor_id"] == user.id
      assert job.args["actor_label"] == user.email
    end

    test "extracts system actor for system admin", %{tenant: tenant} do
      system_actor = %Backfill.Actor{
        user: nil,
        tenant: nil,
        tenant_user: nil,
        is_system_admin: true
      }

      notification = build_notification(tenant, :create, actor: system_actor)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["actor_type"] == "system"
      assert job.args["actor_id"] == nil
      assert job.args["actor_label"] == "System"
    end

    test "extracts API client actor for api-authenticated operations", %{tenant: tenant} do
      api_actor = %Backfill.Actor{
        user: nil,
        tenant: tenant,
        tenant_user: nil,
        role: :member
      }

      notification = build_notification(tenant, :create, actor: api_actor)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["actor_type"] == "api"
      assert job.args["actor_label"] == "API Client"
    end

    test "falls back to system for nil actor", %{tenant: tenant} do
      notification = build_notification(tenant, :create, actor: nil)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["actor_type"] == "system"
      assert job.args["actor_label"] == "System"
    end

    test "captures ip_address from actor", %{tenant: tenant, actor: actor} do
      actor_with_ip = %{actor | ip_address: "10.0.0.1"}
      notification = build_notification(tenant, :create, actor: actor_with_ip)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["ip_address"] == "10.0.0.1"
    end

    test "attributes impersonated mutations to the admin and records the target", %{
      tenant: tenant,
      actor: actor,
      user: target_user
    } do
      admin_user = %{
        id: Ecto.UUID.generate(),
        email: "admin@example.com"
      }

      impersonated_actor = %{actor | impersonator: admin_user}
      notification = build_notification(tenant, :create, actor: impersonated_actor)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["actor_type"] == "user"
      assert job.args["actor_id"] == admin_user.id
      assert job.args["actor_label"] == admin_user.email
      assert job.args["metadata"]["impersonator_user_id"] == admin_user.id
      assert job.args["metadata"]["impersonated_user_id"] == target_user.id
    end
  end

  # ============================================================================
  # Action Humanization
  # ============================================================================

  describe "action humanization" do
    test "humanizes :ingest as 'created'", %{tenant: tenant, actor: actor} do
      notification = build_notification(tenant, :create, actor: actor, action_name: :ingest)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["summary"] =~ "created"
    end

    test "humanizes :create as 'created'", %{tenant: tenant, actor: actor} do
      notification = build_notification(tenant, :create, actor: actor, action_name: :create)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["summary"] =~ "created"
    end

    test "humanizes :update as 'updated'", %{tenant: tenant, actor: actor} do
      notification = build_notification(tenant, :update, actor: actor, action_name: :update)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["summary"] =~ "updated"
    end

    test "humanizes :destroy as 'deleted'", %{tenant: tenant, actor: actor} do
      notification = build_notification(tenant, :destroy, actor: actor, action_name: :destroy)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["summary"] =~ "deleted"
    end
  end

  describe "record identifiers" do
    test "uses the receipt's document number ahead of the receipt number", %{tenant: tenant} do
      data = %{
        id: Ecto.UUID.generate(),
        tenant_id: tenant.id,
        document_number: "SR-123",
        receipt_number: "old-123",
        source_id: "external-123"
      }

      notification =
        build_notification(tenant, :create,
          resource: Backfill.Resources.Finance.SalesReceipt,
          data: data
        )

      assert :ok = AuditNotifier.notify(notification)
      job = latest_audit_job()
      assert job.args["summary"] == "System created Sales Receipt #SR-123"
      assert job.args["resource_id"] == data.id
    end

    test "uses a readable source reference without exposing descriptive fallbacks", %{
      tenant: tenant
    } do
      id = Ecto.UUID.generate()

      for {source_id, expected} <- [
            {"external-123", "external-123"},
            {"api-" <> String.duplicate("a", 64), String.slice(id, 0, 8) <> ".."}
          ] do
        data = %{
          id: id,
          tenant_id: tenant.id,
          source_id: source_id,
          description: "Confidential notes",
          vendor_name: "Confidential vendor",
          amount: Decimal.new("123.45"),
          currency: "USD"
        }

        notification =
          build_notification(tenant, :create,
            resource: Backfill.Resources.Finance.Expense,
            data: data
          )

        assert :ok = AuditNotifier.notify(notification)
        job = latest_audit_job()
        assert job.args["summary"] == "System created Expense #{expected}"
        assert Map.take(job.args["metadata"], ~w(description vendor_name amount currency)) == %{}
      end
    end

    test "keeps the invited email in nonfinancial summaries", %{tenant: tenant} do
      notification =
        build_notification(tenant, :create,
          resource: Backfill.Resources.TenantUser,
          action_name: :create_invite,
          data: %{tenant_id: tenant.id, invited_email: "member@example.com"}
        )

      assert :ok = AuditNotifier.notify(notification)
      assert latest_audit_job().args["summary"] == "System invited Tenant User member@example.com"
    end
  end

  # ============================================================================
  # Metadata Building
  # ============================================================================

  describe "create metadata" do
    test "captures key identifying fields", %{tenant: tenant, actor: actor} do
      data = %{
        id: Ecto.UUID.generate(),
        tenant_id: tenant.id,
        name: "Widget",
        email: "test@example.com",
        invoice_number: "INV-001",
        status: :active,
        type: :product
      }

      notification = build_notification(tenant, :create, actor: actor, data: data)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      metadata = job.args["metadata"]
      assert metadata["name"] == "Widget"
      assert metadata["email"] == "test@example.com"
      assert metadata["invoice_number"] == "INV-001"
      assert metadata["status"] == "active"
      assert metadata["type"] == "product"
    end

    test "omits nil fields from metadata", %{tenant: tenant, actor: actor} do
      data = %{
        id: Ecto.UUID.generate(),
        tenant_id: tenant.id,
        name: "Widget",
        email: nil,
        invoice_number: nil
      }

      notification = build_notification(tenant, :create, actor: actor, data: data)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      metadata = job.args["metadata"]
      assert metadata["name"] == "Widget"
      refute Map.has_key?(metadata, "email")
      refute Map.has_key?(metadata, "invoice_number")
    end
  end

  describe "destroy metadata" do
    test "captures deleted_id", %{tenant: tenant, actor: actor} do
      resource_id = Ecto.UUID.generate()

      data = %{
        id: resource_id,
        tenant_id: tenant.id
      }

      notification = build_notification(tenant, :destroy, actor: actor, data: data)

      assert :ok = AuditNotifier.notify(notification)

      job = latest_audit_job()
      assert job.args["metadata"]["deleted_id"] == resource_id
    end
  end

  # ============================================================================
  # Skip Logic
  # ============================================================================

  describe "skip logic" do
    test "skips read actions", %{tenant: tenant, actor: actor} do
      notification = build_notification(tenant, :read, actor: actor)

      assert :ok = AuditNotifier.notify(notification)

      refute_enqueued(
        worker: Backfill.Workers.AuditLogWorker,
        args: %{"action" => "invoice.read"}
      )
    end

    test "skips events without tenant_id", %{actor: actor} do
      notification = %Ash.Notifier.Notification{
        resource: Backfill.Resources.Invoice,
        action: %{name: :create, type: :create},
        data: %{id: Ecto.UUID.generate()},
        changeset: nil,
        actor: actor
      }

      assert :ok = AuditNotifier.notify(notification)
    end
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp build_notification(tenant, action_type, opts) do
    actor = Keyword.get(opts, :actor)
    action_name = Keyword.get(opts, :action_name, action_type)

    data =
      Keyword.get(opts, :data, %{
        id: Ecto.UUID.generate(),
        tenant_id: tenant.id,
        invoice_number: "INV-001"
      })

    %Ash.Notifier.Notification{
      resource: Keyword.get(opts, :resource, Backfill.Resources.Invoice),
      action: %{name: action_name, type: action_type},
      data: data,
      changeset: nil,
      actor: actor
    }
  end

  defp latest_audit_job do
    Oban.Job
    |> Ecto.Query.where([j], j.worker == "Backfill.Workers.AuditLogWorker")
    |> Ecto.Query.order_by([j], desc: j.id)
    |> Ecto.Query.limit(1)
    |> Backfill.Repo.one!()
  end
end
