# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.InvoicePDFTest do
  use ExUnit.Case, async: true

  alias Backfill.PDF.InvoicePDF

  @moduletag :tmp_dir

  unless System.find_executable("pdftotext") do
    @moduletag skip: "Invoice PDF text checks require Poppler's pdftotext"
  end

  test "renders the payment due date separately from the document date", %{tmp_dir: dir} do
    text = invoice_text(dir, ~D[2026-06-15], ~D[2026-07-15])

    assert text =~ "June 12, 2026"
    assert text =~ "Due Date: July 15, 2026"
  end

  test "falls back to the effective date when the due date is nil", %{tmp_dir: dir} do
    assert invoice_text(dir, ~D[2026-07-03], nil) =~ "Due Date: July 03, 2026"
  end

  test "shows a dash when both due and effective dates are nil", %{tmp_dir: dir} do
    assert invoice_text(dir, nil, nil) =~ "Due Date: —"
  end

  defp invoice_text(dir, effective_date, due_date) do
    invoice = %{
      document_number: "INV-42",
      document_date: ~D[2026-06-12],
      effective_date: effective_date,
      due_date: due_date,
      approval_status: :approved,
      currency: "USD",
      total_amount: Decimal.new("10.00")
    }

    assert {:ok, pdf} = InvoicePDF.generate(invoice, nil, [])
    path = Path.join(dir, "invoice.pdf")
    File.write!(path, pdf)
    assert {text, 0} = System.cmd("pdftotext", ["-layout", path, "-"])
    String.replace(text, ~r/\s+/, " ")
  end
end
