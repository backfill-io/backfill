# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Attachments do
  @moduledoc """
  Transport-agnostic core for record-level file attachments.

  Used by
  the REST API (`BackfillWeb.Api.Attachments.Controller`). Persists files in the
  polymorphic `attachments` table via the `Backfill.Domains.Document` code
  interface, supporting every record type registered in
  `Backfill.Attachments.RecordTypes`.

  Authorization is delegated to the owning record: each operation pre-checks
  that the actor can read the owner and (for writes) holds its write
  permission, and `Document.*` re-verifies inside the transaction via
  `VerifyOwnerAccess`. Invoice and expense additionally keep their inline
  attachment columns in sync so the existing UI keeps rendering the most
  recent attachment during the dedicated-table migration.

  ## Return shape

  Functions return `{:ok, result}` or `{:error, reason}` where `reason` is one
  of `{:validation, msg}`, `{:not_found, msg}`, `{:forbidden, msg}`,
  `{:storage, term}`, or `{:unexpected, term}`. Transports map these to their
  own HTTP error format.
  """

  alias Backfill.Attachments.RecordTypes
  alias Backfill.Domains.{Document, Finance, Import}
  alias Backfill.Permissions
  alias Backfill.Storage

  @max_file_size 10_000_000

  # Record types that still carry inline attachment columns + a UI upload slot.
  @inline_types ~w(invoice expense)

  @document_types %{
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".png" => "image/png",
    ".gif" => "image/gif",
    ".webp" => "image/webp",
    ".pdf" => "application/pdf",
    ".doc" => "application/msword",
    ".docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".xls" => "application/vnd.ms-excel",
    ".xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
  }

  # Expenses are receipts — images or PDFs only, matching the UI's rules.
  @image_pdf_types Map.take(@document_types, ~w(.jpg .jpeg .png .gif .webp .pdf))

  @type error ::
          {:validation, String.t()}
          | {:not_found, String.t()}
          | {:forbidden, String.t()}
          | {:storage, term()}
          | {:unexpected, term()}

  @doc "Maximum decoded file size in bytes."
  def max_file_size, do: @max_file_size

  @doc "Sorted list of record types an agent can attach to."
  def supported_types, do: Enum.sort(RecordTypes.all_types())

  @doc "Whether the given string is a supported record type."
  def valid_type?(type), do: is_binary(type) and RecordTypes.valid_type?(type)

  @doc "The API write scope for a record type (e.g. \"finance:write\")."
  def write_perm(resource_type) do
    {_module, perm} = RecordTypes.resource_and_write_perm(resource_type)
    perm
  end

  @doc "The API read scope for a record type (e.g. \"finance:read\")."
  def read_perm(resource_type) do
    resource_type |> write_perm() |> String.replace_suffix(":write", ":read")
  end

  # ===========================================================================
  # attach
  # ===========================================================================

  @doc """
  Validate, store, and record an attachment.

  Required keys: `:tenant_id`, `:actor`, `:record_type`, `:record_id`,
  `:filename`, `:content_type`, and one of `:data` (binary) or
  `:base64_content`. Optional: `:kind`, `:title`, `:description`, `:source`.

  Returns `{:ok, %{attachment: attachment, storage_path: key, byte_size: n}}`.
  """
  @spec attach(map()) :: {:ok, map()} | {:error, error()}
  def attach(params) do
    tenant_id = params[:tenant_id]
    actor = params[:actor]

    with {:ok, resource_type} <- normalize_resource_type(params[:record_type]),
         {:ok, record_id} <- cast_uuid(params[:record_id], "record_id"),
         {:ok, filename} <- validate_filename(params[:filename]),
         {:ok, content_type} <-
           validate_content_type(resource_type, filename, params[:content_type]),
         {:ok, kind} <- resolve_kind(resource_type, params[:kind]),
         {:ok, data} <- resolve_data(params),
         :ok <- validate_size(data),
         {:ok, owner} <- authorize_owner(resource_type, record_id, tenant_id, actor, :write),
         file = %{kind: kind, filename: filename, content_type: content_type, data: data},
         {:ok, attachment, key} <-
           store_and_record(resource_type, owner, tenant_id, actor, file, params) do
      track_upload(resource_type, tenant_id, actor, filename, content_type, key, data, params)

      {:ok, %{attachment: attachment, storage_path: key, byte_size: byte_size(data)}}
    end
  end

  # ===========================================================================
  # list / get / download
  # ===========================================================================

  @doc "List all attachment entries for a record, most recent first."
  @spec list(String.t(), String.t(), String.t(), map()) :: {:ok, [map()]} | {:error, error()}
  def list(resource_type, record_id, tenant_id, actor) do
    with {:ok, resource_type} <- normalize_resource_type(resource_type),
         {:ok, record_id} <- cast_uuid(record_id, "record_id"),
         {:ok, _owner} <- authorize_owner(resource_type, record_id, tenant_id, actor, :read) do
      {:ok, fetch_entries(resource_type, record_id, tenant_id, actor)}
    end
  end

  @doc """
  Fetch a single attachment entry. When `attachment_id` is nil, returns the
  most recent attachment for the record.
  """
  @spec get(String.t(), String.t(), String.t() | nil, String.t(), map()) ::
          {:ok, map()} | {:error, error()}
  def get(resource_type, record_id, attachment_id, tenant_id, actor) do
    with {:ok, resource_type} <- normalize_resource_type(resource_type),
         {:ok, record_id} <- cast_uuid(record_id, "record_id"),
         {:ok, _owner} <- authorize_owner(resource_type, record_id, tenant_id, actor, :read) do
      fetch_one_entry(resource_type, record_id, attachment_id, tenant_id, actor)
    end
  end

  @doc "Normalize an `Attachment` record into a JSON-friendly metadata map."
  @spec entry(struct() | map()) :: map()
  def entry(attachment), do: attachment_entry(attachment)

  @doc "Load the binary content for an entry, returning `{:ok, entry_with_base64_content}`."
  @spec load_content(map()) :: {:ok, map()} | {:error, error()}
  def load_content(%{"storage_path" => path} = entry) do
    case Storage.get_attachment(path) do
      {:ok, data} ->
        {:ok,
         entry
         |> Map.put("base64_content", Base.encode64(data))
         |> Map.put("byte_size", byte_size(data))}

      {:error, reason} ->
        {:error, {:storage, reason}}
    end
  end

  @doc """
  Fetch raw bytes for a download response.

  Returns `{:ok, %{filename: f, content_type: ct, data: binary}}`.
  """
  @spec download(String.t(), String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, error()}
  def download(resource_type, record_id, attachment_id, tenant_id, actor) do
    with {:ok, entry} <- get(resource_type, record_id, attachment_id, tenant_id, actor),
         {:ok, data} <- read_blob(entry["storage_path"]) do
      {:ok,
       %{
         filename: entry["filename"],
         content_type: entry["content_type"] || "application/octet-stream",
         data: data
       }}
    end
  end

  # ===========================================================================
  # delete
  # ===========================================================================

  @doc "Delete a specific attachment and enqueue storage cleanup."
  @spec delete(String.t(), String.t(), String.t(), String.t(), map()) ::
          {:ok, String.t()} | {:error, error()}
  def delete(resource_type, record_id, attachment_id, tenant_id, actor) do
    with {:ok, resource_type} <- normalize_resource_type(resource_type),
         {:ok, record_id} <- cast_uuid(record_id, "record_id"),
         {:ok, attachment_id} <- cast_uuid(attachment_id, "attachment_id"),
         {:ok, attachment} <-
           fetch_attachment(resource_type, record_id, attachment_id, tenant_id, actor),
         {:ok, _} <- destroy(attachment, tenant_id, actor) do
      resync_inline_after_delete(resource_type, record_id, attachment, tenant_id, actor)
      {:ok, attachment_id}
    end
  end

  # ===========================================================================
  # Validation
  # ===========================================================================

  defp normalize_resource_type(type) when is_binary(type) do
    if RecordTypes.valid_type?(type) do
      {:ok, type}
    else
      {:error,
       {:validation,
        "Unsupported resource_type #{inspect(type)}. Supported resource types: " <>
          Enum.join(supported_types(), ", ") <> "."}}
    end
  end

  defp normalize_resource_type(_), do: {:error, {:validation, "resource_type is required"}}

  defp cast_uuid(value, field) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, {:validation, "#{field} must be a valid UUID"}}
    end
  end

  defp cast_uuid(_value, field), do: {:error, {:validation, "#{field} is required"}}

  defp validate_filename(filename) when is_binary(filename) do
    filename = Path.basename(String.trim(filename))

    cond do
      filename == "" -> {:error, {:validation, "filename is required"}}
      String.contains?(filename, <<0>>) -> {:error, {:validation, "filename is invalid"}}
      true -> {:ok, filename}
    end
  end

  defp validate_filename(_), do: {:error, {:validation, "filename is required"}}

  defp validate_content_type(resource_type, filename, content_type)
       when is_binary(content_type) do
    allowed_types = allowed_types(resource_type)
    ext = filename |> Path.extname() |> String.downcase()
    normalized = normalize_content_type(content_type)

    cond do
      not Map.has_key?(allowed_types, ext) ->
        {:error, {:validation, "Invalid file extension for #{resource_type}: #{ext}"}}

      normalized != Map.fetch!(allowed_types, ext) ->
        {:error,
         {:validation,
          "Invalid content_type for #{filename}: expected #{Map.fetch!(allowed_types, ext)}"}}

      true ->
        {:ok, normalized}
    end
  end

  defp validate_content_type(_, _, _), do: {:error, {:validation, "content_type is required"}}

  defp resolve_kind(resource_type, nil), do: {:ok, default_kind(resource_type)}

  defp resolve_kind(_resource_type, kind) when kind in ["attachment", "receipt", "generated"],
    do: {:ok, kind}

  defp resolve_kind(_resource_type, kind),
    do:
      {:error,
       {:validation, "Invalid kind #{inspect(kind)}. Allowed: attachment, receipt, generated."}}

  defp default_kind("expense"), do: "receipt"
  defp default_kind(_), do: "attachment"

  defp resolve_data(%{data: data}) when is_binary(data), do: {:ok, data}
  defp resolve_data(%{base64_content: content}), do: decode_content(content)
  defp resolve_data(_), do: {:error, {:validation, "base64_content is required"}}

  defp decode_content(content) when is_binary(content) do
    case Base.decode64(content) do
      {:ok, data} when data != "" -> {:ok, data}
      {:ok, _} -> {:error, {:validation, "base64_content must not be empty"}}
      :error -> {:error, {:validation, "base64_content is not valid base64"}}
    end
  end

  defp decode_content(_), do: {:error, {:validation, "base64_content is required"}}

  defp validate_size(data) when byte_size(data) <= @max_file_size, do: :ok

  defp validate_size(_data),
    do: {:error, {:validation, "File is too large. Maximum size is #{@max_file_size} bytes."}}

  defp allowed_types("expense"), do: @image_pdf_types
  defp allowed_types(_), do: @document_types

  defp normalize_content_type(content_type) do
    content_type
    |> String.downcase()
    |> String.split(";", parts: 2)
    |> hd()
    |> String.trim()
  end

  # ===========================================================================
  # Authorization
  # ===========================================================================

  # Pre-check owner access before touching storage. `VerifyOwnerAccess` inside
  # the Document actions re-verifies; this gives clean errors and avoids storing
  # blobs for unauthorized or missing records.
  defp authorize_owner(resource_type, record_id, tenant_id, actor, mode) do
    {module, write_perm} = RecordTypes.resource_and_write_perm(resource_type)

    case Ash.get(module, record_id, actor: actor, tenant: tenant_id) do
      {:ok, owner} ->
        if mode == :write and not Permissions.has_permission?(actor, write_perm) and
             not Backfill.BookkeepingAccess.attach?(actor, owner, :create) do
          {:error, {:forbidden, "insufficient write permission on #{resource_type}"}}
        else
          {:ok, owner}
        end

      _ ->
        {:error, {:not_found, "#{resource_type} not found: #{record_id}"}}
    end
  end

  # ===========================================================================
  # Persistence
  # ===========================================================================

  defp store_and_record(resource_type, owner, tenant_id, actor, file, params) do
    %{kind: kind, filename: filename, content_type: content_type, data: data} = file
    record_id = owner.id
    attachment_id = Ash.UUID.generate()

    case Storage.put_record_attachment(
           tenant_id,
           resource_type,
           record_id,
           attachment_id,
           filename,
           data
         ) do
      {:ok, %{key: key}} ->
        attrs = %{
          tenant_id: tenant_id,
          record_type: resource_type,
          record_id: record_id,
          kind: kind,
          filename: filename,
          content_type: content_type,
          byte_size: byte_size(data),
          storage_path: key,
          meta: build_meta(params)
        }

        case record_attachment(attrs, owner, actor) do
          {:ok, attachment} ->
            {:ok, attachment, key}

          {:error, error} ->
            # Roll back the just-stored blob so a denied/invalid create leaves no orphan.
            _ = Storage.delete_attachment(key)
            {:error, {:unexpected, error}}
        end

      {:error, reason} ->
        {:error, {:storage, reason}}
    end
  end

  # Keep the owner lock taken by VerifyOwnerAccess until both representations
  # of the attachment are durable. Blob storage stays outside this transaction.
  defp record_attachment(%{record_type: type} = attrs, owner, actor) when type in @inline_types do
    tenant = attrs.tenant_id

    Ash.transact(
      Backfill.Resources.Attachment,
      fn ->
        with {:ok, attachment} <- Document.create_attachment(attrs, tenant: tenant, actor: actor),
             {:ok, _} <- sync_inline(type, owner, attachment, tenant, actor) do
          attachment
        end
      end,
      tenant: tenant
    )
  end

  defp record_attachment(attrs, _owner, actor),
    do: Document.create_attachment(attrs, tenant: attrs.tenant_id, actor: actor)

  defp build_meta(params) do
    %{"source" => "api"}
    |> put_optional("title", params[:title])
    |> put_optional("description", params[:description])
    |> put_optional("source", params[:source])
  end

  # Dual-write the inline attachment columns for invoice/expense so the web UI
  # and existing read tools keep rendering the most recent attachment.
  defp sync_inline("invoice", invoice, file, tenant_id, actor) do
    Finance.attach_invoice_file(
      invoice,
      %{
        attachment_url: nil,
        attachment_filename: file && file.filename,
        attachment_content_type: file && file.content_type,
        attachment_storage_path: file && file.storage_path
      },
      tenant: tenant_id,
      actor: actor
    )
  end

  defp sync_inline("expense", expense, file, tenant_id, actor) do
    Finance.attach_expense_receipt(
      expense,
      %{
        receipt_url: nil,
        receipt_filename: file && file.filename,
        receipt_content_type: file && file.content_type,
        receipt_storage_path: file && file.storage_path
      },
      tenant: tenant_id,
      actor: actor
    )
  end

  # File Cabinet / audit parity for the two record types that already tracked
  # uploads. Best-effort: the Attachment row is the source of truth.
  defp track_upload(resource_type, tenant_id, actor, filename, content_type, key, data, params)
       when resource_type in @inline_types do
    upload_type =
      case resource_type do
        "invoice" -> "invoice_attachment"
        "expense" -> "expense_receipt"
      end

    meta =
      %{
        "upload_type" => upload_type,
        "linked_type" => resource_type,
        "linked_id" => params[:record_id],
        "source" => "api"
      }
      |> put_optional("title", params[:title])
      |> put_optional("description", params[:description])

    upload =
      Import.create_upload!(
        %{tenant_id: tenant_id, filename: filename, content_type: content_type, meta: meta},
        tenant: tenant_id,
        actor: actor
      )

    sha256 = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

    upload =
      Import.mark_upload_uploaded!(
        upload,
        %{byte_size: byte_size(data), sha256: sha256, storage_path: key},
        tenant: tenant_id,
        actor: actor
      )

    Import.mark_upload_committed!(upload, %{}, tenant: tenant_id, actor: actor)
  rescue
    _ -> :ok
  end

  defp track_upload(
         _resource_type,
         _tenant_id,
         _actor,
         _filename,
         _content_type,
         _key,
         _data,
         _params
       ),
       do: :ok

  # ===========================================================================
  # Reads
  # ===========================================================================

  defp fetch_entries(resource_type, record_id, tenant_id, actor) do
    rows =
      case Document.list_attachments_for_record(resource_type, record_id,
             tenant: tenant_id,
             actor: actor
           ) do
        {:ok, rows} -> rows
        _ -> []
      end

    rows
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
    |> merge_legacy_inline(resource_type, record_id, tenant_id, actor)
    |> Enum.map(&attachment_entry/1)
  end

  defp fetch_one_entry(resource_type, record_id, attachment_id, tenant_id, actor)
       when is_binary(attachment_id) do
    with {:ok, attachment} <-
           fetch_attachment(resource_type, record_id, attachment_id, tenant_id, actor) do
      {:ok, attachment_entry(attachment)}
    end
  end

  defp fetch_one_entry(resource_type, record_id, _attachment_id, tenant_id, actor) do
    case fetch_entries(resource_type, record_id, tenant_id, actor) do
      [most_recent | _] -> {:ok, most_recent}
      [] -> {:error, {:not_found, "No attachment found for #{resource_type} #{record_id}"}}
    end
  end

  defp fetch_attachment(resource_type, record_id, attachment_id, tenant_id, actor) do
    with {:ok, attachment_id} <- cast_uuid(attachment_id, "attachment_id") do
      case Document.get_attachment(attachment_id, tenant: tenant_id, actor: actor) do
        {:ok, %{record_type: ^resource_type, record_id: ^record_id} = attachment} ->
          {:ok, attachment}

        _ ->
          {:error,
           {:not_found, "Attachment #{attachment_id} not found for #{resource_type} #{record_id}"}}
      end
    end
  end

  # For invoice/expense, surface a pre-migration inline-only attachment that has
  # no row in the attachments table yet. New uploads dual-write, so storage paths
  # match and dedupe to a single entry.
  defp merge_legacy_inline(rows, resource_type, record_id, tenant_id, actor)
       when resource_type in @inline_types do
    case legacy_inline_entry(resource_type, record_id, tenant_id, actor) do
      nil ->
        rows

      legacy ->
        if Enum.any?(rows, &(&1.storage_path == legacy.storage_path)),
          do: rows,
          else: rows ++ [legacy]
    end
  end

  defp merge_legacy_inline(rows, _resource_type, _record_id, _tenant_id, _actor), do: rows

  defp legacy_inline_entry("invoice", record_id, tenant_id, actor) do
    case Finance.get_canonical_invoice(record_id, tenant: tenant_id, actor: actor) do
      {:ok, %{attachment_storage_path: path} = invoice} when is_binary(path) ->
        %{
          legacy: true,
          kind: "attachment",
          filename: invoice.attachment_filename,
          content_type: invoice.attachment_content_type,
          storage_path: path
        }

      _ ->
        nil
    end
  end

  defp legacy_inline_entry("expense", record_id, tenant_id, actor) do
    case Finance.get_expense(record_id, tenant: tenant_id, actor: actor) do
      {:ok, %{receipt_storage_path: path} = expense} when is_binary(path) ->
        %{
          legacy: true,
          kind: "receipt",
          filename: expense.receipt_filename,
          content_type: expense.receipt_content_type,
          storage_path: path
        }

      _ ->
        nil
    end
  end

  defp attachment_entry(%{legacy: true} = entry) do
    %{
      "attachment_id" => nil,
      "kind" => entry.kind,
      "filename" => entry.filename,
      "content_type" => entry.content_type,
      "storage_path" => entry.storage_path,
      "legacy" => true
    }
  end

  defp attachment_entry(attachment) do
    %{
      "attachment_id" => attachment.id,
      "kind" => attachment.kind,
      "filename" => attachment.filename,
      "content_type" => attachment.content_type,
      "byte_size" => attachment.byte_size,
      "storage_path" => attachment.storage_path,
      "uploaded_by" => attachment.uploaded_by,
      "inserted_at" => attachment.inserted_at && DateTime.to_iso8601(attachment.inserted_at)
    }
  end

  defp read_blob(path) do
    case Storage.get_attachment(path) do
      {:ok, data} -> {:ok, data}
      {:error, reason} -> {:error, {:storage, reason}}
    end
  end

  # ===========================================================================
  # Delete helpers
  # ===========================================================================

  defp destroy(attachment, tenant_id, actor) do
    case Document.destroy_attachment(attachment, tenant: tenant_id, actor: actor) do
      {:ok, result} -> {:ok, result}
      :ok -> {:ok, attachment}
      {:error, error} -> {:error, {:unexpected, error}}
    end
  end

  # When the deleted attachment was the one mirrored into the inline columns,
  # re-point the inline columns at the next most-recent attachment (or clear).
  defp resync_inline_after_delete(resource_type, record_id, deleted, tenant_id, actor)
       when resource_type in @inline_types do
    owner = inline_owner(resource_type, record_id, tenant_id, actor)

    if owner && inline_storage_path(resource_type, owner) == deleted.storage_path do
      repoint_inline(resource_type, record_id, owner, tenant_id, actor)
    end
  end

  defp resync_inline_after_delete(_resource_type, _record_id, _deleted, _tenant_id, _actor),
    do: :ok

  defp repoint_inline(resource_type, record_id, owner, tenant_id, actor) do
    latest = latest_attachment(resource_type, record_id, tenant_id, actor)
    sync_inline(resource_type, owner, latest, tenant_id, actor)
  end

  defp latest_attachment(resource_type, record_id, tenant_id, actor) do
    case Document.list_attachments_for_record(resource_type, record_id,
           tenant: tenant_id,
           actor: actor
         ) do
      {:ok, rows} -> Enum.max_by(rows, & &1.inserted_at, DateTime, fn -> nil end)
      _ -> nil
    end
  end

  defp inline_owner("invoice", record_id, tenant_id, actor) do
    case Finance.get_canonical_invoice(record_id, tenant: tenant_id, actor: actor) do
      {:ok, invoice} -> invoice
      _ -> nil
    end
  end

  defp inline_owner("expense", record_id, tenant_id, actor) do
    case Finance.get_expense(record_id, tenant: tenant_id, actor: actor) do
      {:ok, expense} -> expense
      _ -> nil
    end
  end

  defp inline_storage_path("invoice", invoice), do: invoice.attachment_storage_path
  defp inline_storage_path("expense", expense), do: expense.receipt_storage_path

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, _key, ""), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)
end
