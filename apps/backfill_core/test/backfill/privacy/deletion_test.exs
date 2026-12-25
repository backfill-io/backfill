# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Privacy.DeletionTest do
  use Backfill.DataCase, async: false

  alias Backfill.{Accounts, AccountsFixtures, Actor, Storage, Tenants, TenantsFixtures}
  alias Backfill.Domains.{Assistant, Finance, Import, Inbox, Ledger, Platform}
  alias Backfill.Privacy.{Deletion, DeletionManifest}
  alias Backfill.Resources.Assistant.{Conversation, Message}
  alias Backfill.Resources.{AuditLog, Upload}
  alias Backfill.Resources.Finance.Proposal
  alias Backfill.Workers.{AuditLogWorker, CsvExportCleanupWorker, TenantDeletionCleanupWorker}

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    previous =
      for key <- [:storage_backend, :local_storage_path],
          do: {key, Application.get_env(:backfill_core, key)}

    Application.put_env(:backfill_core, :storage_backend, :local)
    Application.put_env(:backfill_core, :local_storage_path, root)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:backfill_core, key)
        {key, value} -> Application.put_env(:backfill_core, key, value)
      end)
    end)

    :ok
  end

  test "company deletion removes rows and job payloads, then erases captured storage without touching another company",
       %{tmp_dir: root} do
    tenant = TenantsFixtures.tenant_fixture()
    other = TenantsFixtures.tenant_fixture()
    {upload, key} = store_upload(tenant)
    {_other_upload, other_key} = store_upload(other)

    {:ok, %{key: attachment_key}} =
      Storage.put_attachment(tenant.id, Ecto.UUID.generate(), "receipt.pdf", "receipt")

    {:ok, %{key: pdf_key}} = Storage.put_pdf(tenant.id, "invoice", Ecto.UUID.generate(), "pdf")

    audit =
      Platform.create_audit_log!(
        %{
          tenant_id: tenant.id,
          actor_type: "user",
          actor_label: "privacy@example.test",
          action: "privacy.test",
          summary: "Synthetic activity"
        },
        tenant: tenant.id,
        authorize?: false
      )

    job =
      %{tenant_id: tenant.id, actor_label: "privacy@example.test"}
      |> AuditLogWorker.new()
      |> Oban.insert!()

    other_job = %{tenant_id: other.id} |> AuditLogWorker.new() |> Oban.insert!()

    historical_root = Path.join(root, "previous-export-location")
    export = Path.join([historical_root, tenant.id, "private.csv"])
    File.mkdir_p!(Path.dirname(export))
    File.write!(export, "private export")

    %{tenant_id: tenant.id, base_dir: historical_root, retention_days: 7}
    |> CsvExportCleanupWorker.new()
    |> Oban.insert!()

    assert {:ok, _} = Tenants.delete_tenant(tenant)
    assert {:error, :not_found} = Tenants.get_tenant(tenant.id)
    assert is_nil(Repo.get(Oban.Job, job.id))
    assert Repo.get(Oban.Job, other_job.id)

    Repo.with_tenant(tenant.id, fn ->
      refute Repo.get(Upload, upload.id)
      refute Repo.get(AuditLog, audit.id)
      assert historical_root in Repo.get!(DeletionManifest, tenant.id).export_roots
    end)

    assert {:ok, _} = Storage.get_upload(key)
    assert :ok = TenantDeletionCleanupWorker.perform(cleanup_job(tenant.id))
    assert {:error, :enoent} = Storage.get_upload(key)
    assert {:error, :enoent} = Storage.get_attachment(attachment_key)
    assert {:error, :enoent} = Storage.get_attachment(pdf_key)
    refute File.exists?(export)
    assert {:ok, "synthetic bytes"} = Storage.get_upload(other_key)
    Repo.with_tenant(tenant.id, fn -> refute Repo.get(DeletionManifest, tenant.id) end)
  end

  test "failed storage erasure retains its manifest and succeeds on retry", %{tmp_dir: root} do
    tenant = TenantsFixtures.tenant_fixture()
    {_upload, key} = store_upload(tenant)
    location = Storage.deletion_location()
    external = Path.join(root, "outside.txt")
    File.write!(external, "keep me")
    link = Path.join([location["root"], location["bucket"], "uploads", tenant.id, "unsafe-link"])
    File.ln_s!(external, link)

    assert {:ok, _} = Tenants.delete_tenant(tenant)
    job = cleanup_job(tenant.id)
    assert {:snooze, 300} = TenantDeletionCleanupWorker.perform(job)
    Repo.with_tenant(tenant.id, fn -> assert Repo.get(DeletionManifest, tenant.id) end)
    assert File.read!(external) == "keep me"

    File.rm!(link)
    assert :ok = TenantDeletionCleanupWorker.perform(job)
    assert {:error, :enoent} = Storage.get_upload(key)
    assert File.read!(external) == "keep me"
  end

  test "rollback keeps company, jobs, and storage and rolls back cleanup authority" do
    tenant = TenantsFixtures.tenant_fixture()
    {_upload, key} = store_upload(tenant)
    job = %{tenant_id: tenant.id} |> AuditLogWorker.new() |> Oban.insert!()

    assert {:error, :abort} =
             Repo.transaction(fn ->
               assert {:ok, _} = Tenants.delete_tenant(tenant)
               Repo.rollback(:abort)
             end)

    assert {:ok, _} = Tenants.get_tenant(tenant.id)
    assert Repo.get(Oban.Job, job.id)
    assert {:ok, "synthetic bytes"} = Storage.get_upload(key)
    Repo.with_tenant(tenant.id, fn -> refute Repo.get(DeletionManifest, tenant.id) end)
  end

  test "missing captured storage root cannot be mistaken for successful erasure", %{tmp_dir: root} do
    tenant = TenantsFixtures.tenant_fixture()
    {_upload, key} = store_upload(tenant)
    assert {:ok, _} = Tenants.delete_tenant(tenant)
    job = cleanup_job(tenant.id)
    moved = root <> "-disconnected"
    File.rename!(root, moved)

    try do
      assert {:snooze, 300} = TenantDeletionCleanupWorker.perform(job)
      Repo.with_tenant(tenant.id, fn -> assert Repo.get(DeletionManifest, tenant.id) end)
      File.mkdir!(root)
      assert {:snooze, 300} = TenantDeletionCleanupWorker.perform(job)
      File.rmdir!(root)
    after
      File.rename!(moved, root)
    end

    assert :ok = TenantDeletionCleanupWorker.perform(job)
    assert {:error, :enoent} = Storage.get_upload(key)
  end

  test "missing root at capture remains pending when upload metadata proves stored files exist",
       %{tmp_dir: root} do
    tenant = TenantsFixtures.tenant_fixture()
    {_upload, key} = store_upload(tenant)
    moved = root <> "-disconnected"
    File.rename!(root, moved)

    job =
      try do
        assert {:ok, _} = Tenants.delete_tenant(tenant)
        job = cleanup_job(tenant.id)
        assert {:snooze, 300} = TenantDeletionCleanupWorker.perform(job)
        job
      after
        File.rename!(moved, root)
      end

    assert :ok = TenantDeletionCleanupWorker.perform(job)
    assert {:error, :enoent} = Storage.get_upload(key)
  end

  test "account deletion removes former-member chats and private uploads but preserves shared books" do
    {_admin, tenant, _} = AccountsFixtures.user_with_tenant_fixture()
    {user, membership} = AccountsFixtures.add_user_to_tenant(tenant, role: :member)
    actor = Actor.new(user, tenant, membership)

    conversation =
      Assistant.create_conversation!(%{tenant_id: tenant.id, title: "Private"},
        tenant: tenant.id,
        actor: actor
      )

    message =
      Assistant.create_message!(
        %{
          tenant_id: tenant.id,
          conversation_id: conversation.id,
          role: :user,
          text: "Private personal note"
        },
        tenant: tenant.id,
        actor: actor
      )

    {private_upload, private_key} =
      store_upload(tenant, %{"purpose" => "assistant", "user_id" => user.id})

    {shared_upload, shared_key} = store_upload(tenant)

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: Ecto.UUID.generate(),
          name: "Shared company vendor"
        },
        tenant: tenant.id,
        actor: actor
      )

    Platform.destroy_tenant_user!(membership, tenant: tenant.id, authorize?: false)

    {_other_admin, other_tenant, _} = AccountsFixtures.user_with_tenant_fixture()

    Platform.create_tenant_user!(
      %{tenant_id: other_tenant.id, user_id: user.id, role: :member, invite_status: :accepted},
      tenant: other_tenant.id,
      authorize?: false
    )

    {other_private_upload, other_private_key} =
      store_upload(other_tenant, %{"purpose" => "assistant", "user_id" => user.id})

    assert {:ok, _} = Accounts.delete_user_account(user)
    assert {:ok, _} = Tenants.get_tenant(tenant.id)
    assert is_nil(Accounts.get_user(user.id))

    manifest =
      Repo.with_tenant(tenant.id, fn ->
        refute Repo.get(Conversation, conversation.id)
        refute Repo.get(Message, message.id)
        refute Repo.get(Upload, private_upload.id)
        assert Repo.get(Upload, shared_upload.id)
        assert Repo.get(Backfill.Resources.Finance.Vendor, vendor.id)

        Repo.one!(
          from(m in DeletionManifest, where: m.tenant_id == ^tenant.id and m.kind == "files")
        )
      end)

    assert :ok = TenantDeletionCleanupWorker.perform(cleanup_job(manifest.id))
    assert {:error, :enoent} = Storage.get_upload(private_key)
    assert {:ok, "synthetic bytes"} = Storage.get_upload(shared_key)

    other_manifest =
      Repo.with_tenant(other_tenant.id, fn ->
        refute Repo.get(Upload, other_private_upload.id)

        Repo.one!(
          from(m in DeletionManifest,
            where: m.tenant_id == ^other_tenant.id and m.kind == "files"
          )
        )
      end)

    assert :ok = TenantDeletionCleanupWorker.perform(cleanup_job(other_manifest.id))
    assert {:error, :enoent} = Storage.get_upload(other_private_key)
    assert {:ok, _} = Tenants.get_tenant(other_tenant.id)
  end

  test "account deletion clears unfinished chat proposals and preserves company reviews" do
    {_admin, tenant, _} = AccountsFixtures.user_with_tenant_fixture()
    {user, membership} = AccountsFixtures.add_user_to_tenant(tenant, role: :member)
    opts = [tenant: tenant.id, actor: Actor.new(user, tenant, membership)]
    conversation = Assistant.create_conversation!(%{tenant_id: tenant.id, title: "Private"}, opts)

    message =
      Assistant.create_message!(
        %{tenant_id: tenant.id, conversation_id: conversation.id, role: :assistant},
        opts
      )

    attrs = %{tenant_id: tenant.id, kind: :payment, payload: %{}, digest: "digest"}

    [draft, dismissed, completed] =
      for status <- [:draft, :dismissed, :complete] do
        Finance.create_proposal!(
          Map.merge(attrs, %{
            command_key: Ecto.UUID.generate(),
            conversation_id: conversation.id,
            message_id: message.id,
            status: status
          }),
          opts
        )
      end

    manual =
      Finance.create_proposal!(
        Map.merge(attrs, %{
          command_key: Ecto.UUID.generate(),
          origin: :manual,
          proposed_by_id: user.id
        }),
        opts
      )

    [draft_task, dismissed_task, manual_task] =
      for proposal <- [draft, dismissed, manual] do
        Inbox.create_task!(
          %{
            tenant_id: tenant.id,
            task_type: :payment_review,
            source_id: proposal.id,
            title: "Review payment",
            metadata: %{"proposal_id" => proposal.id}
          },
          opts
        )
      end

    assert {:ok, _} = Accounts.delete_user_account(user)

    Repo.with_tenant(tenant.id, fn ->
      refute Repo.get(Backfill.Resources.Inbox.Task, draft_task.id)
      refute Repo.get(Backfill.Resources.Inbox.Task, dismissed_task.id)
      assert Repo.get(Backfill.Resources.Inbox.Task, manual_task.id)
      refute Repo.get(Proposal, draft.id)
      refute Repo.get(Proposal, dismissed.id)
      assert Repo.get(Proposal, completed.id)
      assert Repo.get(Proposal, manual.id)
    end)

    assert {:ok, _} = Tenants.delete_tenant(tenant)

    Repo.with_tenant(tenant.id, fn ->
      refute Repo.get(Proposal, completed.id)
      refute Repo.get(Proposal, manual.id)
    end)
  end

  test "operator reconciliation refuses a live tenant and captures cleanup for a historical deleted ID" do
    tenant = TenantsFixtures.tenant_fixture()
    assert {:error, :tenant_still_exists} = Deletion.reconcile_deleted_tenant(tenant.id)

    old_id = Ecto.UUID.generate()

    {:ok, %{key: key}} =
      Storage.put_attachment(old_id, Ecto.UUID.generate(), "old.pdf", "old bytes")

    assert {:ok, manifest} = Deletion.reconcile_deleted_tenant(old_id)
    assert :ok = TenantDeletionCleanupWorker.perform(cleanup_job(manifest.id))
    assert {:error, :enoent} = Storage.get_attachment(key)
  end

  test "deleting an account preserves visible administrative evidence with detached attribution" do
    {user, _tenant, _membership} = AccountsFixtures.user_with_tenant_fixture()
    assert {:ok, entry} = Backfill.Admin.log_action(user.id, "privacy.synthetic", "user", user.id)

    assert {:ok, _} = Accounts.delete_user_account(user)
    assert is_nil(Repo.get!(Backfill.Admin.AuditLog, entry.id).actor_id)
    {entries, _count} = Backfill.Admin.list_audit_logs(action: "privacy.synthetic")
    assert Enum.any?(entries, &(&1.id == entry.id and &1.actor_email == "Deleted account"))
  end

  test "operator cleanup removes private files left by an older account deletion and refuses a live account" do
    {_admin, tenant, _} = AccountsFixtures.user_with_tenant_fixture()
    {user, _membership} = AccountsFixtures.add_user_to_tenant(tenant, role: :member)
    {upload, key} = store_upload(tenant, %{"purpose" => "assistant", "user_id" => user.id})
    assert {:error, :user_still_exists} = Deletion.reconcile_deleted_user(user.id)
    Repo.delete!(user)

    assert {:ok, :cleaned} = Deletion.reconcile_deleted_user(user.id)

    manifest =
      Repo.with_tenant(tenant.id, fn ->
        refute Repo.get(Upload, upload.id)

        Repo.one!(
          from(m in DeletionManifest, where: m.tenant_id == ^tenant.id and m.kind == "files")
        )
      end)

    assert :ok = TenantDeletionCleanupWorker.perform(cleanup_job(manifest.id))
    assert {:error, :enoent} = Storage.get_upload(key)
  end

  test "daily reconciliation retains private-file authority after company deletion" do
    {_admin, tenant, _} = AccountsFixtures.user_with_tenant_fixture()
    {user, _membership} = AccountsFixtures.add_user_to_tenant(tenant, role: :member)
    {_upload, key} = store_upload(tenant, %{"purpose" => "assistant", "user_id" => user.id})
    assert {:ok, _} = Accounts.delete_user_account(user)

    private_manifest =
      Repo.with_tenant(tenant.id, fn ->
        Repo.one!(
          from(m in DeletionManifest, where: m.tenant_id == ^tenant.id and m.kind == "files")
        )
      end)

    assert {:ok, _} = Tenants.delete_tenant(tenant)
    assert cleanup_job(private_manifest.id)
    Repo.delete!(cleanup_job(private_manifest.id))
    assert :ok = TenantDeletionCleanupWorker.perform(%Oban.Job{args: %{}})
    assert :ok = TenantDeletionCleanupWorker.perform(cleanup_job(private_manifest.id))
    assert :ok = TenantDeletionCleanupWorker.perform(cleanup_job(tenant.id))
    assert {:error, :enoent} = Storage.get_upload(key)
  end

  test "company cleanup preserves captured CSV volume identity through retirement and storage outages",
       %{tmp_dir: base} do
    tenant = TenantsFixtures.tenant_fixture()
    root = Path.join(base, "external-exports")
    path = Path.join([root, tenant.id, "private.csv"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "private financial export")
    assert {:ok, _} = CsvExportCleanupWorker.retain_location(tenant.id, %{"base_dir" => root})
    moved = root <> "-offline"
    File.rename!(root, moved)

    assert {:ok, _} = Tenants.delete_tenant(tenant)
    job = cleanup_job(tenant.id)
    assert {:snooze, 300} = TenantDeletionCleanupWorker.perform(job)
    File.mkdir!(root)
    assert {:snooze, 300} = TenantDeletionCleanupWorker.perform(job)
    File.rmdir!(root)
    File.rename!(moved, root)
    assert File.read!(path) == "private financial export"
    assert :ok = TenantDeletionCleanupWorker.perform(job)
    refute File.exists?(path)
    Repo.with_tenant(tenant.id, fn -> refute Repo.get(DeletionManifest, tenant.id) end)
  end

  test "two captured CSV volumes at one path are completed independently", %{tmp_dir: base} do
    tenant = TenantsFixtures.tenant_fixture()
    root = Path.join(base, "exports")
    path = Path.join([root, tenant.id, "private.csv"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "older volume")
    CsvExportCleanupWorker.retain_location(tenant.id, %{"base_dir" => root})
    old_volume = root <> "-old"
    File.rename!(root, old_volume)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "newer volume")
    CsvExportCleanupWorker.retain_location(tenant.id, %{"base_dir" => root})

    assert {:ok, _} = Tenants.delete_tenant(tenant)
    job = cleanup_job(tenant.id)
    assert {:snooze, 300} = TenantDeletionCleanupWorker.perform(job)
    refute File.exists?(path)
    assert File.read!(Path.join([old_volume, tenant.id, "private.csv"])) == "older volume"
    File.rmdir!(root)
    File.rename!(old_volume, root)
    assert :ok = TenantDeletionCleanupWorker.perform(job)
    refute File.exists?(path)
  end

  defp store_upload(tenant, meta \\ %{}) do
    upload =
      Import.create_upload!(%{tenant_id: tenant.id, filename: "synthetic.pdf", meta: meta},
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, key} = Storage.put_upload(tenant.id, upload.id, upload.filename, "synthetic bytes")

    upload =
      Import.mark_upload_uploaded!(upload, %{storage_path: key, byte_size: 15},
        tenant: tenant.id,
        authorize?: false
      )

    {upload, key}
  end

  defp cleanup_job(id) do
    Repo.one!(
      from(j in Oban.Job,
        where:
          j.worker == "Backfill.Workers.TenantDeletionCleanupWorker" and
            fragment("?->>'deletion_id'", j.args) == ^id
      )
    )
  end
end
