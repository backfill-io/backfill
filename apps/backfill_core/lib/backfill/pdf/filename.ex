# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.Filename do
  @moduledoc "Download names for generated PDFs, based on the dates printed on the documents."

  def invoice(invoice, company) do
    date = invoice.document_date || DateTime.to_date(invoice.recorded_at || invoice.inserted_at)
    number = component(invoice.document_number) || "INV-#{String.slice(invoice.id, 0, 8)}"
    build(date, company, "Invoice", number)
  end

  def build(%Date{} = date, company, type, identifier \\ nil) do
    [
      Date.to_iso8601(date),
      component(company) || "Company",
      component(identifier),
      component(type, 40) || "Document"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" - ")
    |> Kernel.<>(".pdf")
  end

  # Bound each variable component in bytes so both identifiers and the type
  # survive even on filesystems with a 255-byte filename limit.
  defp component(value, max_bytes \\ 96) do
    value
    |> to_string()
    |> String.normalize(:nfc)
    |> String.replace(~r/[\p{Cc}\p{Cf}<>:"\/\\|?*;]+/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.byte_slice(0, max_bytes)
    |> String.trim_trailing()
    |> case do
      "" -> nil
      name -> name
    end
  end
end
