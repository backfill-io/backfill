# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.FilenameTest do
  use ExUnit.Case, async: true

  alias Backfill.PDF.Filename

  test "normalizes unsafe characters within each component" do
    name =
      Filename.build(
        ~D[2026-12-10],
        "  Café/Co\\North\r\n",
        "Reconciliation",
        "Checking: \"Q4\"; <net>|?*\u202E"
      )

    assert name == "2026-12-10 - Café Co North - Checking Q4 net - Reconciliation.pdf"
  end

  test "long multibyte names keep a valid basename, identifier and file type" do
    long = String.duplicate("預算表", 100)
    name = Filename.build(~D[2026-12-10], long, "Reconciliation", "Checking " <> long)

    assert String.valid?(name)
    assert byte_size(name) <= 255
    assert name =~ " - Checking 預算表"
    assert String.ends_with?(name, " - Reconciliation.pdf")
  end

  test "missing invoice fields fall back to persisted values" do
    invoice = %{
      id: "12345678-abcd",
      document_number: " ",
      document_date: nil,
      recorded_at: ~U[2020-04-01 12:00:00Z]
    }

    assert Filename.invoice(invoice, nil) == "2020-04-01 - Company - INV-12345678 - Invoice.pdf"
  end
end
