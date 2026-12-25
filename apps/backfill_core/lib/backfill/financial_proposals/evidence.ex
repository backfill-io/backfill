# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Evidence do
  @moduledoc """
  Validates supplied source files and binds their bytes to a review. An invoice
  or payment can be submitted without one.
  The original remains private to reviewers. Issued invoices receive a separate
  attachment so removing an attachment cannot destroy the source evidence.
  """

  alias Backfill.Domains.{Document, Finance, Import}
  alias Backfill.{FinancialProposals, Storage}

  @uploads {__MODULE__, :uploads}

  # Storage is outside the database transaction. Track only files created by
  # this synchronous edit, never existing evidence or replayed requests. An
  # uncertain commit (e.g. a lost connection) must not delete reviewed files.
  def with_rollback_cleanup(transaction) do
    previous = Process.put(@uploads, [])

    try do
      case transaction.() do
        {:error, _} = rollback ->
          Enum.each(Process.get(@uploads), &Storage.delete_attachment/1)
          rollback

        committed ->
          committed
      end
    after
      if previous == nil, do: Process.delete(@uploads), else: Process.put(@uploads, previous)
    end
  end

  @max_bytes 5_000_000

  def decode(kind, [
        %{"filename" => name, "content_type" => type, "base64_content" => encoded} = file
      ])
      when map_size(file) == 3 and is_binary(name) and byte_size(name) in 1..180 and
             is_binary(encoded) and byte_size(encoded) <= 6_666_668 do
    with false <- Regex.match?(~r{[/\\\x00-\x1f\x7f]}, name),
         {:ok, bytes} when byte_size(bytes) in 1..@max_bytes <- Base.decode64(encoded),
         true <- supported?(kind, type, String.downcase(Path.extname(name)), bytes) do
      {:ok, %{filename: name, content_type: type, sha256: hash(bytes), bytes: bytes}}
    else
      _ -> {:error, :invalid_evidence}
    end
  end

  def decode(_, _), do: {:error, :invalid_evidence}

  defp supported?(:invoice_import, "application/pdf", ".pdf", <<"%PDF-", _::binary>>), do: true

  defp supported?(:payment, "image/png", ".png", <<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>),
    do: true

  defp supported?(:payment, "image/jpeg", ext, <<255, 216, 255, _::binary>>)
       when ext in [".jpg", ".jpeg"], do: true

  defp supported?(_, _, _, _), do: false

  def reference(file) do
    %{
      "id" => Ecto.UUID.generate(),
      "filename" => file.filename,
      "content_type" => file.content_type,
      "sha256" => file.sha256
    }
  end

  def store(actor, ref, file) do
    id = ref["id"]

    with {:ok, key} <- Storage.put_upload(actor.tenant.id, id, file.filename, file.bytes) do
      attrs = %{
        id: id,
        tenant_id: actor.tenant.id,
        filename: file.filename,
        content_type: file.content_type,
        byte_size: byte_size(file.bytes),
        sha256: file.sha256,
        storage_path: key
      }

      persist(key, fn ->
        Import.stage_proposal_evidence(attrs, FinancialProposals.opts(actor))
      end)
    end
  end

  def verify(%{origin: origin, evidence: %{"attachments" => [ref]}} = proposal, actor)
      when origin in [:api, :operator] do
    with {:ok, upload} <- FinancialProposals.evidence_upload(actor, proposal.id, ref["id"]),
         true <- upload.status == :committed and upload.meta["purpose"] == "financial_proposal",
         true <- upload.content_type == ref["content_type"] and upload.filename == ref["filename"],
         {:ok, bytes} <- Storage.get_upload(upload.storage_path),
         true <- byte_size(bytes) == upload.byte_size and hash(bytes) == ref["sha256"] do
      {:ok, {upload, bytes}}
    else
      _ -> {:error, :invalid_evidence}
    end
  end

  # Staging records an empty list when no file was supplied. Any other shape means
  # the record of a file was lost.
  def verify(%{origin: origin, evidence: %{"attachments" => []}}, _)
      when origin in [:api, :operator],
      do: {:ok, nil}

  def verify(%{origin: :api}, _), do: {:error, :invalid_evidence}

  def verify(%{origin: :operator, kind: kind}, _) when kind in [:invoice_import, :payment],
    do: {:error, :invalid_evidence}

  def verify(_, _), do: {:ok, nil}

  def attach(%{kind: :invoice_import} = proposal, actor, {upload, bytes}) do
    id = proposal.result["document_id"]
    tenant_id = actor.tenant.id
    opts = FinancialProposals.opts(actor)

    with {:ok, invoice} <- Finance.get_canonical_invoice(id, opts),
         {:ok, %{key: key}} <-
           Storage.put_record_attachment(
             tenant_id,
             "invoice",
             id,
             Ecto.UUID.generate(),
             upload.filename,
             bytes
           ) do
      attrs = %{
        tenant_id: tenant_id,
        record_type: "invoice",
        record_id: id,
        kind: "attachment",
        filename: upload.filename,
        content_type: upload.content_type,
        byte_size: upload.byte_size,
        storage_path: key,
        meta: %{
          "source" => "financial_proposal",
          "proposal_id" => proposal.id,
          "source_upload_id" => upload.id
        }
      }

      persist(key, fn -> attach_invoice(invoice, attrs, opts) end)
    end
  end

  # Payment screenshots can contain multiple deposits. Keep them on the review.
  def attach(_, _, _), do: :ok

  defp attach_invoice(invoice, attrs, opts) do
    with {:ok, _} <- Document.create_attachment(attrs, opts) do
      Finance.attach_invoice_file(
        invoice,
        %{
          attachment_url: nil,
          attachment_filename: attrs.filename,
          attachment_content_type: attrs.content_type,
          attachment_storage_path: attrs.storage_path
        },
        opts
      )
    end
  end

  defp persist(key, write) do
    case write.() do
      {:ok, _} ->
        if keys = Process.get(@uploads), do: Process.put(@uploads, [key | keys])
        :ok

      {:error, _} ->
        Storage.delete_attachment(key)
        {:error, :invalid_evidence}
    end
  rescue
    error ->
      Storage.delete_attachment(key)
      reraise error, __STACKTRACE__
  end

  defp hash(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
