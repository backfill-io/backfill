# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceDiscountTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Backfill.Contracts.Surface.InvoiceProjectionData
  alias Backfill.Resources.DocumentLine
  alias BackfillWeb.Canonical.InvoiceLive
  alias BackfillWeb.Canonical.InvoiceLive.Views
  alias BackfillWeb.Components.{DocumentTable, TransactionTotalsPanel}
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Live.Canonical.DocumentLineItems
  alias Phoenix.LiveView.{Socket, Utils}

  @invoice %{
    document_number: "INV-DISCOUNT",
    document_date: ~D[2026-07-02],
    effective_date: ~D[2026-07-03],
    due_date: ~D[2026-08-01],
    currency: "USD",
    approval_status: :approved,
    subtotal: Decimal.new("100.00"),
    discount_amount: Decimal.new("10.00"),
    tax_amount: Decimal.new("0.00"),
    total_amount: Decimal.new("90.00"),
    metadata: %{}
  }

  defp detail_lines do
    [
      %DocumentLine{
        line_type: "service",
        description: "Consulting",
        amount: Decimal.new("100.00")
      },
      %DocumentLine{
        line_type: "discount",
        description: "Early payment",
        amount: Decimal.new("10.00")
      }
    ]
  end

  test "the detail table shows only the service and the totals deduct the discount once" do
    lines = detail_lines()
    items = DocumentLineItems.for_detail(%{lines: lines}) |> Views.detail_line_items()

    html = render_component(&DocumentTable.line_items/1, lines: items, currency: "USD")
    assert html =~ "Consulting"
    assert html =~ "$100.00"
    refute html =~ "Early payment"

    totals =
      render_component(&TransactionTotalsPanel.transaction_totals_panel/1,
        id: "invoice-detail-totals-panel",
        variant: :details,
        currency: "USD",
        line_items: items,
        fallback_totals: DocumentTotalsSource.rollup_totals(@invoice)
      )

    assert totals =~ "-$10.00"
    assert totals =~ "$90.00"

    assert %{"lines" => [%{"line_type" => "service"}, %{"line_type" => "discount"}]} =
             InvoiceProjectionData.from_document(@invoice, lines: lines)
  end

  @tag :tmp_dir
  test "the PDF download prints one deduction without an additional discount item", %{
    tmp_dir: dir
  } do
    items = DocumentLineItems.for_detail(%{lines: detail_lines()}) |> Views.detail_line_items()

    socket =
      Phoenix.Component.assign(%Socket{},
        tenant: %{name: "Example"},
        selected_invoice: @invoice,
        invoice_customer: nil,
        invoice_line_items: items
      )

    assert {:noreply, socket} = InvoiceLive.handle_event("download_pdf", %{}, socket)

    assert [["download_file", %{data: data, content_type: "application/pdf"}]] =
             Utils.get_push_events(socket)

    assert "%PDF-" <> _ = pdf = Base.decode64!(data)

    if pdftotext = System.find_executable("pdftotext") do
      path = Path.join(dir, "invoice.pdf")
      File.write!(path, pdf)
      assert {text, 0} = System.cmd(pdftotext, ["-layout", path, "-"])

      assert text =~ ~r/Consulting.*\$100\.00 USD/
      refute text =~ "Early payment"
      assert text =~ ~r/Discount\s*[-−]\$10\.00 USD/u
      assert text =~ ~r/Total\s*\$90\.00 USD/
      assert length(Regex.scan(~r/\$10\.00 USD/, text)) == 1
    end
  end

  test "fallback lines retain their types and untyped items stay visible" do
    payload = [
      %{"line_type" => "service", "description" => "Discount consulting", "amount" => "100.00"},
      %{"line_type" => "discount", "description" => "Early payment", "amount" => "10.00"},
      %{"line_type" => "shipping", "amount" => "5.00"},
      %{"description" => "Legacy item", "amount" => "1.00"}
    ]

    for key <- ["lines", "line_items"] do
      lines = DocumentLineItems.for_detail(%{lines: [], payload: %{key => payload}})
      assert Enum.map(lines, & &1["line_type"]) == ["service", "discount", "shipping", nil]
      assert [service, shipping, legacy] = Views.detail_line_items(lines)
      assert service["description"] == "Discount consulting"
      assert shipping["amount"] == "5.00"
      assert legacy["description"] == "Legacy item"
    end
  end
end
