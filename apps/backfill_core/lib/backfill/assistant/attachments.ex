# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.Attachments do
  @moduledoc "Private chat uploads; provider blocks are reconstructed from verified stored blobs."
  alias Backfill.{Assistant, Storage, Uploads}
  alias Backfill.Domains.Import

  def store(actor, path, filename) do
    with {:ok, actor} <- Assistant.enabled_actor(actor),
         {:ok, %{size: size}} when size <= 25_000_000 <- File.stat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, type} <- content_type(bytes) do
      upload =
        Uploads.create_session!(
          actor.tenant,
          %{
            filename: Path.basename(filename),
            content_type: type,
            meta: %{"purpose" => "assistant", "user_id" => actor.user.id}
          },
          actor: actor
        )

      upload = Uploads.store_blob!(actor.tenant, upload, bytes, actor: actor)
      {:ok, %{"id" => upload.id, "filename" => upload.filename, "sha256" => upload.sha256}}
    else
      _ -> {:error, "Upload a PDF, PNG, or JPEG up to 25 MB."}
    end
  rescue
    _ -> {:error, "The attachment could not be stored. Please try again."}
  end

  def blocks(actor, attachments) when is_list(attachments) and length(attachments) <= 5 do
    Enum.reduce_while(attachments, {:ok, []}, fn attachment, {:ok, blocks} ->
      with {:ok, upload} <- Import.get_upload(attachment["id"], Assistant.opts(actor)),
           true <-
             upload.meta["purpose"] == "assistant" and upload.meta["user_id"] == actor.user.id,
           true <- upload.sha256 == attachment["sha256"],
           {:ok, block} <- upload_block(upload) do
        {:cont, {:ok, blocks ++ [block]}}
      else
        _ ->
          {:halt,
           {:error, "An attachment is unavailable or has changed. Please attach it again."}}
      end
    end)
  end

  def blocks(_, _), do: {:error, "Attach at most five files."}

  @doc "Builds a provider block from an authorized upload after re-verifying its stored bytes."
  def upload_block(upload) do
    with true <- is_binary(upload.storage_path) and is_binary(upload.sha256),
         {:ok, bytes} <- Storage.get_upload(upload.storage_path),
         true <- byte_size(bytes) <= 25_000_000,
         true <- Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == upload.sha256,
         {:ok, type} <- content_type(bytes) do
      {:ok,
       %{
         type: if(type == "application/pdf", do: "document", else: "image"),
         source: %{type: "base64", media_type: type, data: Base.encode64(bytes)}
       }}
    else
      _ -> {:error, "The file is unavailable or has changed."}
    end
  end

  defp content_type(<<"%PDF-", _::binary>>), do: {:ok, "application/pdf"}
  defp content_type(<<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>), do: {:ok, "image/png"}
  defp content_type(<<255, 216, 255, _::binary>>), do: {:ok, "image/jpeg"}
  defp content_type(_), do: {:error, :unsupported_file}
end
