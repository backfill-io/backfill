# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Uploads.LinkResolver do
  @moduledoc """
  Resolves linked records for a batch of uploads.

  Returns a map of `%{upload_id => link_info}` where link_info contains
  type, label, path, and status for the linked record.
  """

  require Ash.Query

  alias Backfill.Resources.ImportJob
  alias Backfill.Resources.Inbox.Task, as: InboxTask

  @doc """
  Resolves linked records for a list of uploads.

  Returns `%{upload_id => %{type: atom, label: String.t(), path: String.t(), status: atom | String.t()}}`.
  """
  def resolve_batch(uploads, opts \\ []) do
    tenant_id = Keyword.fetch!(opts, :tenant)

    csv_imports = resolve_csv_imports(uploads, tenant_id)
    doc_extractions = resolve_doc_extractions(uploads, tenant_id)
    attachments = resolve_attachments(uploads)

    Map.merge(csv_imports, Map.merge(doc_extractions, attachments))
  end

  # CSV imports — uploads that have an import_job_id
  defp resolve_csv_imports(uploads, tenant_id) do
    uploads_with_jobs =
      Enum.filter(uploads, fn u -> u.import_job_id != nil end)

    if uploads_with_jobs == [] do
      %{}
    else
      job_ids = Enum.map(uploads_with_jobs, & &1.import_job_id) |> Enum.uniq()

      jobs =
        ImportJob
        |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant_id)
        |> Ash.Query.filter(id in ^job_ids)
        |> Ash.read!()
        |> Map.new(fn j -> {j.id, j} end)

      Map.new(uploads_with_jobs, fn upload ->
        case Map.get(jobs, upload.import_job_id) do
          nil ->
            {upload.id, nil}

          job ->
            {upload.id,
             %{
               type: :import_job,
               label: "Import: #{job.stream}",
               path: "/imports/#{job.id}",
               status: job.status
             }}
        end
      end)
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()
    end
  end

  # Document extractions — uploads with meta["upload_type"] == "document_extraction"
  defp resolve_doc_extractions(uploads, tenant_id) do
    doc_uploads =
      Enum.filter(uploads, fn u ->
        get_in(u.meta, ["upload_type"]) == "document_extraction" and is_nil(u.import_job_id)
      end)

    if doc_uploads == [] do
      %{}
    else
      upload_ids = Enum.map(doc_uploads, & &1.id)

      tasks =
        InboxTask
        |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant_id)
        |> Ash.Query.filter(source_type == "upload" and source_id in ^upload_ids)
        |> Ash.read!()
        |> Map.new(fn t -> {t.source_id, t} end)

      Map.new(doc_uploads, fn upload ->
        case Map.get(tasks, upload.id) do
          nil ->
            {upload.id, nil}

          task ->
            {upload.id,
             %{
               type: :inbox_task,
               label: task.title,
               path: "/inbox/#{task.id}",
               status: task.status
             }}
        end
      end)
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()
    end
  end

  # Attachments — linked_type and linked_id in meta (zero queries needed)
  defp resolve_attachments(uploads) do
    uploads
    |> Enum.filter(fn u ->
      get_in(u.meta, ["linked_type"]) in ["invoice", "expense"]
    end)
    |> Map.new(fn upload ->
      linked_type = upload.meta["linked_type"]
      linked_id = upload.meta["linked_id"]

      path =
        case linked_type do
          "invoice" -> "/invoices/#{linked_id}"
          "expense" -> "/expenses/#{linked_id}"
        end

      {upload.id,
       %{
         type: String.to_existing_atom(linked_type),
         label: "#{String.capitalize(linked_type)} attachment",
         path: path,
         status: nil
       }}
    end)
  end
end
