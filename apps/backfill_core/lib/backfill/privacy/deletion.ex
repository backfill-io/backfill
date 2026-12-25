# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Privacy.Deletion do
  @moduledoc "Company erasure and private account cleanup, with durable storage cleanup."

  import Ecto.Query

  alias Backfill.{Accounts, Repo, Storage, Tenants}
  alias Backfill.Accounts.User
  alias Backfill.Domains.Platform
  alias Backfill.FinancialProposals.Workspace.Store.{Batch, Request}
  alias Backfill.Privacy.DeletionManifest
  alias Backfill.Resources.Assistant.{Conversation, Message}
  alias Backfill.Resources.Finance.Proposal
  alias Backfill.Resources.Inbox.Task
  alias Backfill.Resources.{Tenant, TenantDestination, Upload}
  alias Backfill.Workers.TenantDeletionCleanupWorker
  alias Ecto.Changeset

  @orphan_tables ~w(
    proposal_batch_requests proposal_batches
    assistant_messages assistant_proposals assistant_conversations audit_logs
    batch_import_dedup digest_sends finance_bank_reconciliations
    finance_bank_transaction_rules finance_classes finance_locations finance_payment_methods
    notification_event_deduplications notification_preferences realtime_import_dedup uploads
  )

  @doc """
  Explicit operator reconciliation for a company deleted before durable cleanup existed.

  Supply all historical CSV roots and the original storage coordinates if configuration
  changed. Refuses a surviving company. Capture cleanup authority before removing rows.
  """
  def reconcile_deleted_tenant(tenant_id, opts \\ []) do
    with {:ok, ^tenant_id} <- Ecto.UUID.cast(tenant_id),
         {:error, :not_found} <- Tenants.get_tenant(tenant_id) do
      tenant_transaction(tenant_id, fn -> reconcile_orphan_rows(tenant_id, opts) end)
    else
      {:ok, _tenant} -> {:error, :tenant_still_exists}
      _ -> {:error, :invalid_tenant_id}
    end
  end

  @doc "Reconcile private data belonging to an account deleted by an older release."
  def reconcile_deleted_user(user_id) do
    with {:ok, ^user_id} <- Ecto.UUID.cast(user_id),
         nil <- Accounts.get_user(user_id) do
      Repo.transact(fn ->
        :ok = delete_private_user_data(user_id)
        {:ok, :cleaned}
      end)
    else
      %User{} -> {:error, :user_still_exists}
      _ -> {:error, :invalid_user_id}
    end
  end

  def delete_tenant(%Tenant{} = tenant) do
    tenant_transaction(tenant.id, fn -> destroy_company_rows(tenant) end)
    |> tap(fn
      {:ok, _} ->
        Phoenix.PubSub.broadcast(
          Backfill.PubSub,
          "assistant:tenant:#{tenant.id}",
          {:assistant_disabled, tenant.id}
        )

      _ ->
        :ok
    end)
  end

  @doc "Remove private account data, including companies the user previously left."
  def delete_private_user_data(user_id) do
    tenants = Repo.with_cross_tenant_lookup(fn -> Platform.list_tenants!(authorize?: false) end)

    Enum.each(tenants, fn tenant ->
      Repo.with_tenant(tenant.id, fn ->
        delete_private_uploads(tenant.id, user_id)
        delete_private_batches(tenant.id, user_id)
        delete_private_conversations(tenant.id, user_id)
        delete_private_notifications(tenant.id, user_id)
      end)
    end)

    cancel_jobs(from(j in Oban.Job, where: fragment("?->>'user_id'", j.args) == ^user_id))
    :ok
  end

  defp tenant_transaction(tenant_id, operation) do
    Repo.transact(fn -> Repo.with_tenant(tenant_id, operation) end)
  end

  defp reconcile_orphan_rows(tenant_id, opts) do
    manifest = capture_company_manifest(tenant_id, opts)

    for table <- @orphan_tables do
      Repo.delete_all(
        from(row in table, where: field(row, :tenant_id) == type(^tenant_id, :binary_id))
      )
    end

    cancel_jobs(tenant_jobs(tenant_id))
    enqueue_cleanup(manifest)
    {:ok, manifest}
  end

  defp destroy_company_rows(tenant) do
    # Destination configuration changes take the same parent lock before retiring roots.
    Repo.one!(from(t in Tenant, where: t.id == ^tenant.id, lock: "FOR UPDATE"))
    manifest = capture_company_manifest(tenant.id, [])

    with {:ok, deleted} <-
           Platform.destroy_tenant(tenant,
             return_destroyed?: true,
             authorize?: false,
             tenant: tenant.id
           ) do
      cancel_jobs(tenant_jobs(tenant.id))
      enqueue_cleanup(manifest)
      {:ok, deleted}
    end
  end

  defp delete_private_uploads(tenant_id, user_id) do
    uploads =
      from(u in Upload,
        where:
          u.tenant_id == ^tenant_id and fragment("?->>'purpose'", u.meta) == "assistant" and
            fragment("?->>'user_id'", u.meta) == ^user_id
      )

    delete_uploads(tenant_id, uploads)
  end

  # Batches, their unfinished drafts and source files are private to one reviewer.
  # Submissions from API keys and completed changes belong to the company, so
  # removing the batch returns its unfinished submissions to the Inbox.
  defp delete_private_batches(tenant_id, user_id) do
    batches =
      from(b in Batch, where: b.tenant_id == ^tenant_id and b.owner_id == ^user_id, select: b.id)

    # An execution locks its batch before each item. Take the same lock first.
    ids = Repo.all(from(b in batches, order_by: b.id, lock: "FOR UPDATE"))

    drafts =
      from(p in Proposal,
        where:
          p.tenant_id == ^tenant_id and p.origin == :operator and
            p.proposed_by_id == ^user_id and p.status in [:draft, :dismissed]
      )

    delete_source_files(tenant_id, drafts)
    Repo.delete_all(drafts)
    Repo.delete_all(from(r in Request, where: r.tenant_id == ^tenant_id and r.batch_id in ^ids))
    Repo.delete_all(from(b in Batch, where: b.tenant_id == ^tenant_id and b.id in ^ids))
  end

  defp delete_source_files(tenant_id, drafts) do
    files =
      for evidence <- Repo.all(from(p in drafts, select: p.evidence)),
          file <- evidence["attachments"] || [],
          do: file["id"]

    uploads =
      from(u in Upload,
        where:
          u.tenant_id == ^tenant_id and u.id in ^files and
            fragment("?->>'purpose'", u.meta) == "financial_proposal"
      )

    delete_uploads(tenant_id, uploads)
  end

  defp delete_uploads(tenant_id, uploads) do
    keys = Repo.all(from(u in uploads, where: not is_nil(u.storage_path), select: u.storage_path))

    if keys != [] do
      %DeletionManifest{
        id: Ecto.UUID.generate(),
        tenant_id: tenant_id,
        kind: "files",
        storage: Storage.deletion_location(expect_files?: true),
        storage_keys: keys
      }
      |> Repo.insert!()
      |> enqueue_cleanup()
    end

    Repo.delete_all(uploads)
  end

  defp delete_private_conversations(tenant_id, user_id) do
    conversations =
      from(c in Conversation,
        where: c.tenant_id == ^tenant_id and c.user_id == ^user_id,
        select: c.id
      )

    # Completed proposals and manual reviews belong to the company.
    {_, removed} =
      Repo.delete_all(
        from(p in Proposal,
          where:
            p.tenant_id == ^tenant_id and p.origin == :assistant and
              p.conversation_id in subquery(conversations) and p.status in [:draft, :dismissed],
          select: p.id
        )
      )

    # A document extraction receipt can refer to a separate upload review.
    # Only remove tasks owned by the deleted proposals.
    Repo.delete_all(
      from(t in Task,
        where:
          t.tenant_id == ^tenant_id and t.task_type in [:payment_review, :journal_entry_review] and
            fragment("?->>'proposal_id'", t.metadata) in ^removed
      )
    )

    Repo.delete_all(
      from(m in Message, where: m.tenant_id == ^tenant_id and m.user_id == ^user_id)
    )

    Repo.delete_all(
      from(c in Conversation, where: c.tenant_id == ^tenant_id and c.user_id == ^user_id)
    )
  end

  defp delete_private_notifications(tenant_id, user_id) do
    ids =
      Repo.all(
        from(n in "notifications",
          where:
            field(n, :tenant_id) == type(^tenant_id, :binary_id) and
              field(n, :user_id) == type(^user_id, :binary_id),
          select: type(field(n, :id), :binary_id)
        )
      )

    cancel_jobs(
      from(j in Oban.Job,
        where:
          j.worker == "Backfill.Workers.EmailWorker" and
            fragment("?->>'notification_id'", j.args) in ^ids
      )
    )

    for table <- ["notification_preferences", "notifications"] do
      Repo.delete_all(
        from(row in table,
          where:
            field(row, :tenant_id) == type(^tenant_id, :binary_id) and
              field(row, :user_id) == type(^user_id, :binary_id)
        )
      )
    end
  end

  defp capture_company_manifest(tenant_id, opts) do
    {roots, locations} = export_cleanup_locations(tenant_id, Keyword.get(opts, :export_roots, []))

    case Repo.one(
           from(m in DeletionManifest,
             where: m.id == ^tenant_id and m.tenant_id == ^tenant_id,
             lock: "FOR UPDATE"
           )
         ) do
      nil ->
        Repo.insert!(%DeletionManifest{
          id: tenant_id,
          tenant_id: tenant_id,
          storage:
            Keyword.get_lazy(opts, :storage, &Storage.deletion_location/0)
            |> Map.put("export_root_locations", locations),
          export_roots: roots
        })

      manifest ->
        previous =
          Map.get_lazy(manifest.storage, "export_root_locations", fn ->
            Enum.map(
              manifest.export_roots,
              &%{"root" => &1, "identity" => Storage.directory_identity(&1, true)}
            )
          end)

        manifest
        |> Changeset.change(
          export_roots: Enum.uniq(manifest.export_roots ++ roots),
          storage:
            Map.put(manifest.storage, "export_root_locations", Enum.uniq(previous ++ locations))
        )
        |> Repo.update!()
    end
  end

  defp export_cleanup_locations(tenant_id, additional_roots) do
    configs =
      Repo.all(
        from(d in TenantDestination,
          where: d.tenant_id == ^tenant_id and d.destination_type == "csv_export",
          select: d.config
        )
      )

    jobs =
      Repo.all(
        from(j in tenant_jobs(tenant_id),
          where: j.worker == "Backfill.Workers.CsvExportCleanupWorker" and j.state != "completed",
          select: j.args
        )
      )

    configured = Enum.map(configs, &Map.get(&1 || %{}, "base_dir")) ++ additional_roots
    expected = configured |> Enum.map(&normalize_root/1) |> Enum.reject(&is_nil/1) |> MapSet.new()

    roots =
      [
        Application.get_env(:backfill_core, :csv_export_base_dir),
        System.get_env("CSV_EXPORTS_PATH"),
        "var/exports",
        "/tmp/exports"
      ] ++
        configured ++ Enum.map(jobs, & &1["base_dir"])

    roots = roots |> Enum.map(&normalize_root/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    {roots, captured_export_locations(roots, jobs, expected)}
  end

  defp captured_export_locations(roots, jobs, expected) do
    historical =
      for job <- jobs, root = normalize_root(job["base_dir"]), is_binary(root) do
        %{
          "root" => root,
          "identity" => job["root_identity"] || Storage.directory_identity(root, true)
        }
      end

    # Never weaken a previous volume identity when that root is currently offline.
    current =
      Enum.map(roots, fn root ->
        %{
          "root" => root,
          "identity" => Storage.directory_identity(root, MapSet.member?(expected, root))
        }
      end)

    Enum.uniq(historical ++ current)
  end

  defp normalize_root(root) when is_binary(root) do
    case String.trim(root) do
      "" -> nil
      value -> Path.expand(value)
    end
  end

  defp normalize_root(_), do: nil

  defp enqueue_cleanup(manifest) do
    %{deletion_id: manifest.id, scope_id: manifest.tenant_id}
    |> TenantDeletionCleanupWorker.new()
    |> Oban.insert!()
  end

  defp cancel_jobs(query) do
    # Cancellation signals stop running jobs; row removal also erases args/errors.
    Oban.cancel_all_jobs(query)
    Repo.delete_all(query)
  end

  defp tenant_jobs(tenant_id) do
    from(j in Oban.Job,
      where:
        fragment("?->>'tenant_id'", j.args) == ^tenant_id or
          fragment("?->>'tenant_id'", j.meta) == ^tenant_id
    )
  end
end
