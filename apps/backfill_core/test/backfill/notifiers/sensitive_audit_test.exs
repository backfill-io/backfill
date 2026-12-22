# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Notifiers.SensitiveAuditTest do
  use Backfill.DataCase, async: false

  alias Ash.Resource.Info
  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Audit
  alias Backfill.Domains.{Finance, Ledger, Platform}
  alias Backfill.Resources.AuditLog
  alias Backfill.Resources.Finance.{Customer, Vendor}
  alias Backfill.Workers.AuditLogWorker

  test "explicit customer events redact nested tax fields before enqueue and on direct writes" do
    {_user, tenant, _membership} = AccountsFixtures.user_with_tenant_fixture()

    attrs = %{
      tenant_id: tenant.id,
      actor_type: "system",
      resource_type: "customer",
      resource_id: Ecto.UUID.generate(),
      action: "customer.update",
      summary: "Updated customer",
      metadata: %{
        changes: %{tax_ids: %{from: [%{value: "000000001"}], to: []}},
        details: [
          %{"tax_ids" => [%{"value" => "000000002"}], "country" => "US", "TiN" => "000000003"}
        ]
      }
    }

    assert :ok = Audit.log_async(attrs)

    job =
      Repo.one!(
        from(j in Oban.Job,
          where:
            j.worker == "Backfill.Workers.AuditLogWorker" and
              fragment("?->>'resource_id'", j.args) == ^attrs.resource_id
        )
      )

    assert job.args["metadata"]["changes"]["tax_ids"] == %{"redacted" => true}

    assert job.args["metadata"]["details"] == [
             %{
               "tax_ids" => %{"redacted" => true},
               "country" => "US",
               "TiN" => %{"redacted" => true}
             }
           ]

    log = Platform.create_audit_log!(attrs, tenant: tenant.id, authorize?: false)
    stored = Repo.with_tenant(tenant.id, fn -> Repo.get!(AuditLog, log.id) end)
    assert stored.metadata == job.args["metadata"]
  end

  test "a legacy queued payload cannot reintroduce a tax number into history" do
    {_user, tenant, _membership} = AccountsFixtures.user_with_tenant_fixture()

    attrs = %{
      "tenant_id" => tenant.id,
      "actor_type" => "system",
      "action" => "vendor.update",
      "resource_type" => "vendor",
      "summary" => "Legacy vendor update",
      "metadata" => %{
        "changes" => %{
          "tax_id_number" => %{"from" => "000000001", "to" => "000000002"},
          "tax_ids" => %{"from" => "[%{value: \"000000003\"}]", "to" => "[]"},
          "metadata" => %{
            "from" => ~s(%{"tax_ids" => [%{"number" => "000000004"}]}),
            "to" => "%{}"
          },
          "name" => %{"from" => "Original", "to" => "Changed"}
        }
      }
    }

    assert :ok = AuditLogWorker.perform(%Oban.Job{args: attrs})
    entry = Repo.with_tenant(tenant.id, fn -> Repo.get_by!(AuditLog, tenant_id: tenant.id) end)
    assert entry.metadata["changes"]["tax_id_number"] == %{"redacted" => true}
    assert entry.metadata["changes"]["tax_ids"] == %{"redacted" => true}
    assert entry.metadata["changes"]["name"]["to"] == "Changed"
    refute Jason.encode!(entry.metadata) =~ "00000000"
  end

  test "editing and clearing tax ID lists never copies old or new IDs to audit jobs or rows" do
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture()
    actor = Actor.new(user, tenant, membership)
    opts = [tenant: tenant.id, actor: actor]

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: Ecto.UUID.generate(),
          name: "Tax ID changes",
          tax_ids: [%{"type" => "SSN", "value" => "000000001"}]
        },
        opts
      )

    vendor
    |> Ash.update!(
      %{tax_ids: [%{"type" => "EIN", "number" => "000000002"}]},
      [action: :update] ++ opts
    )
    |> Ash.update!(%{tax_ids: []}, [action: :update] ++ opts)

    jobs =
      Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "Backfill.Workers.AuditLogWorker" and
              fragment("?->>'resource_id'", j.args) == ^vendor.id
        )
      )

    assert Enum.sort(Enum.map(jobs, & &1.args["action"])) == [
             "vendor.ingest",
             "vendor.update",
             "vendor.update"
           ]

    for job <- jobs do
      refute String.contains?(Jason.encode!(job.args), ~w(000000001 000000002))
      assert :ok = AuditLogWorker.perform(job)
    end

    logs =
      Repo.with_tenant(tenant.id, fn ->
        Repo.all(
          from(l in AuditLog, where: l.resource_id == ^vendor.id and l.action == "vendor.update")
        )
      end)

    assert length(logs) == 2

    for entry <- logs do
      assert entry.metadata["changes"]["tax_ids"] == %{"redacted" => true}
      assert entry.actor_id == user.id
    end

    assert Info.attribute(Vendor, :tax_ids).sensitive?
    assert Info.attribute(Customer, :tax_ids).sensitive?
  end

  test "customer and vendor metadata changes omit identifier aliases before enqueue and after saving" do
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture()
    actor = Actor.new(user, tenant, membership)
    opts = [tenant: tenant.id, actor: actor]
    old = %{"tin" => "000000001", "region" => "west"}

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_id" => Ecto.UUID.generate(),
            "name" => "Customer",
            "metadata" => old
          }
        },
        opts
      )

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_id: Ecto.UUID.generate(),
          source_system: "api",
          name: "Vendor",
          metadata: old
        },
        opts
      )

    for record <- [customer, vendor] do
      metadata = %{
        "nested" => [%{"taxIds" => [%{"value" => "000000002"}]}],
        "import" => Jason.encode!(%{"EIN" => "000000003"}),
        "region" => "east"
      }

      Ash.update!(record, %{metadata: metadata}, [action: :update] ++ opts)

      job =
        Repo.one!(
          from(j in Oban.Job,
            where:
              j.worker == "Backfill.Workers.AuditLogWorker" and
                fragment("?->>'resource_id'", j.args) == ^record.id and
                fragment("?->>'action'", j.args) in ["vendor.update", "customer.update"]
          )
        )

      refute Jason.encode!(job.args) =~ "00000000"
      changes = job.args["metadata"]["changes"]["metadata"]
      assert changes["from"] =~ "west"
      assert changes["to"] =~ "east"
      assert :ok = AuditLogWorker.perform(job)

      log =
        Repo.with_tenant(tenant.id, fn ->
          Repo.get_by!(AuditLog, resource_id: record.id, action: job.args["action"])
        end)

      assert log.metadata == job.args["metadata"]
    end
  end

  test "historical changes are masked on all audit reads without rewriting immutable rows" do
    {_user, tenant, _membership} = AccountsFixtures.user_with_tenant_fixture()
    opts = [tenant: tenant.id, authorize?: false]
    resource_id = Ecto.UUID.generate()

    changes = %{
      "tax_ids" => %{"from" => "[]", "to" => "[%{value: \"000000001\"}]"},
      "tax_id_number" => %{"from" => "000000002", "to" => nil},
      "metadata" => %{
        "from" => ~s(%{"tin" => "000000003"}),
        "to" => ~s(%{"taxIds" => [%{"value" => "000000004"}]})
      },
      "source_metadata" => %{
        "from" => ~s(%{"tax_id_last4" => "0099"}),
        "to" => ~s(%{EIN: "000000005"})
      },
      "name" => %{"from" => "A", "to" => "B"}
    }

    log =
      Repo.with_tenant(tenant.id, fn ->
        Repo.insert!(%AuditLog{
          id: Ecto.UUID.generate(),
          tenant_id: tenant.id,
          resource_type: "vendor",
          resource_id: resource_id,
          actor_type: "system",
          action: "vendor.update",
          summary: "Legacy vendor update",
          inserted_at: DateTime.utc_now(),
          metadata: %{"changes" => changes}
        })
      end)

    assert [by_resource] = Platform.list_audit_logs_for_resource!("vendor", resource_id, opts)
    assert [by_tenant] = Platform.list_audit_logs!(%{resource_type_filter: "vendor"}, opts)

    for event <- [by_resource, by_tenant, Ash.get!(AuditLog, log.id, opts)] do
      assert event.metadata["changes"]["tax_ids"] == %{"redacted" => true}
      assert event.metadata["changes"]["tax_id_number"] == %{"redacted" => true}
      assert event.metadata["changes"]["name"] == changes["name"]

      refute String.contains?(
               Jason.encode!(event.metadata),
               ~w(000000001 000000002 000000003 000000004 000000005 0099)
             )
    end

    assert Repo.with_tenant(tenant.id, fn -> Repo.get!(AuditLog, log.id).metadata["changes"] end) ==
             changes
  end

  test "sensitive changes retain attribution without copying tax numbers into jobs or history" do
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture()
    actor = Actor.new(user, tenant, membership)
    old_tax = "000000001"
    new_tax = "000000002"
    assert Info.attribute(Vendor, :tax_id_number).sensitive?

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: Ecto.UUID.generate(),
          name: "Privacy synthetic vendor",
          tax_id_type: :ssn,
          tax_id_number: old_tax
        },
        tenant: tenant.id,
        actor: actor
      )

    changed =
      vendor
      |> Ash.Changeset.for_update(
        :update,
        %{tax_id_number: new_tax, name: "Updated synthetic vendor"},
        tenant: tenant.id,
        actor: actor
      )
      |> Ash.update!()

    job =
      Repo.one!(
        from(j in Oban.Job,
          where:
            j.worker == "Backfill.Workers.AuditLogWorker" and
              fragment("?->>'resource_id'", j.args) == ^vendor.id and
              fragment("?->>'action'", j.args) == "vendor.update"
        )
      )

    assert job.args["metadata"]["changes"]["tax_id_number"] == %{"redacted" => true}
    assert job.args["actor_id"] == user.id
    assert job.args["metadata"]["changes"]["name"]["to"] == "Updated synthetic vendor"

    assert :ok = AuditLogWorker.perform(job)

    changed
    |> Ash.Changeset.for_update(:update, %{tax_id_number: nil}, tenant: tenant.id, actor: actor)
    |> Ash.update!()

    entry =
      Repo.with_tenant(tenant.id, fn ->
        Repo.get_by!(AuditLog,
          tenant_id: tenant.id,
          resource_id: vendor.id,
          action: "vendor.update"
        )
      end)

    assert entry.metadata["changes"]["tax_id_number"] == %{"redacted" => true}
    assert entry.actor_type == "user"
    assert entry.actor_id == user.id

    assert Repo.get!(Oban.Job, job.id).args["metadata"]["changes"]["tax_id_number"] == %{
             "redacted" => true
           }
  end
end
