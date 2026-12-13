# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.DownloadHeaders do
  @moduledoc false

  @allowed_content_types Backfill.Attachments.ContentTypes.allowed()

  @doc "Returns a browser-safe content type from a fixed allowlist."
  def content_type(content_type) when content_type in @allowed_content_types,
    do: content_type

  def content_type(_content_type), do: "application/octet-stream"

  @doc "Builds safe content type and disposition values for inline previews."
  def preview("image/svg+xml"), do: {"application/octet-stream", "attachment"}
  def preview(content_type), do: {content_type(content_type), "inline"}

  @doc "Builds a header-safe Content-Disposition value for file downloads."
  def content_disposition(disposition, filename)
      when disposition in ["attachment", "inline"] do
    filename = safe_filename(filename)
    ascii_filename = ascii_filename(filename)
    encoded_filename = URI.encode(filename, &rfc5987_unescaped?/1)

    ~s(#{disposition}; filename="#{ascii_filename}"; filename*=UTF-8''#{encoded_filename})
  end

  defp safe_filename(filename) do
    filename
    |> to_string()
    |> Path.basename()
    |> String.replace(~r/[\x00-\x1F\x7F]/u, "_")
    |> String.replace(~r/["\\;]/u, "_")
    |> case do
      "" -> "download"
      safe -> safe
    end
  end

  defp ascii_filename(filename) do
    filename
    |> String.replace(~r/[^\x20-\x7E]/u, "_")
    |> case do
      "" -> "download"
      ascii -> ascii
    end
  end

  defp rfc5987_unescaped?(char) do
    char in ?a..?z or
      char in ?A..?Z or
      char in ?0..?9 or
      char in [?-, ?., ?_, ?~]
  end
end
