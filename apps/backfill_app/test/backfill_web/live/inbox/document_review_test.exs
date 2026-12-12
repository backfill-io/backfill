# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.DocumentReviewTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Backfill.DocumentExtractionEvidence
  alias BackfillWeb.InboxLive.DocumentReview

  @lines [
    %{"description" => "Design", "quantity" => "1", "rate" => "1000.00", "amount" => "1000.00"},
    %{"description" => "Hosting", "quantity" => "2", "rate" => "125.00", "amount" => ""}
  ]

  describe "invoice extraction form" do
    test "shows draft totals from the reviewed lines" do
      doc = render_review(metadata("invoice", %{"total_amount" => 1250.0}), @lines)

      totals = doc |> LazyHTML.query_by_id("inbox-document-review-totals-panel") |> text()
      assert totals =~ "Draft totals"
      assert totals =~ ~r/Subtotal\s*\$1,250\.00/
      assert totals =~ ~r/Total amount\s*\$1,250\.00/

      assert doc |> LazyHTML.query_by_id("inbox-document-review-total-mismatch") |> Enum.empty?()
    end

    test "flags an extracted total the reviewed lines do not add up to" do
      doc = render_review(metadata("invoice", %{"total_amount" => "1350.00"}), @lines)

      assert doc |> LazyHTML.query_by_id("inbox-document-review-total-mismatch") |> text() =~
               ~r/document total is \$1,350\.00,\s*but the lines add up to \$1,250\.00/
    end

    test "confirms the uploaded PDF will be attached to the new invoice" do
      doc = render_review(metadata("invoice", %{}), @lines)

      attachment = doc |> LazyHTML.query_by_id("doc-review-source-attachment") |> text()
      assert attachment =~ "Example Print Studio-TEST-INV-002.pdf"
      assert attachment =~ "0.08 MB"
      assert attachment =~ "This file will be attached to the new invoice."
    end
  end

  test "receipt form confirms the upload will be attached to the new expense" do
    doc = render_review(metadata("receipt", %{"receipt_total" => "18.75"}), [])

    assert doc |> LazyHTML.query_by_id("doc-review-source-attachment") |> text() =~
             "This file will be attached to the new expense."
  end

  defp render_review(metadata, line_items) do
    render_component(&DocumentReview.document_review_form/1,
      task: %{id: Ecto.UUID.generate(), metadata: metadata},
      document_form: %{},
      line_items: line_items
    )
    |> LazyHTML.from_fragment()
  end

  defp metadata(document_type, extracted) do
    Map.merge(
      %{
        "document_type" => document_type,
        "currency" => "USD",
        "filename" => "Example Print Studio-TEST-INV-002.pdf",
        "content_type" => "application/pdf",
        DocumentExtractionEvidence.metadata_key() => %{"file" => %{"byte_size" => 81_234}}
      },
      extracted
    )
  end

  defp text(node), do: node |> LazyHTML.text() |> String.replace(~r/\s+/, " ")
end
