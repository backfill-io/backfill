# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceEditFallbackTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Document, Finance}
  alias Backfill.FinanceFixtures

  setup [:register_and_log_in_user]

  setup %{tenant: tenant, conn: conn} do
    opts = [tenant: tenant.id, actor: conn.assigns.actor]

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "api",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Imported customer"
          }
        },
        opts
      )

    invoice =
      FinanceFixtures.create_canonical_invoice!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: Ecto.UUID.generate(),
          document_type: "finance.invoice",
          document_number: "INV-IMPORTED",
          customer_id: customer.id,
          approval_status: :approved,
          payment_status: :paid,
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          amount_paid: Decimal.new("100.00"),
          balance_due: Decimal.new("0.00"),
          document_date: ~D[2026-05-02],
          effective_date: ~D[2026-05-01],
          due_date: ~D[2026-05-16],
          recorded_at: ~U[2026-05-02 12:00:00Z]
        },
        opts
      )

    %{invoice: invoice, opts: opts}
  end

  test "an invoice without history opens read-only and refuses a submitted edit", %{
    conn: conn,
    invoice: invoice,
    opts: opts
  } do
    assert [] = Document.list_document_versions!(invoice.id, opts)
    {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/edit")

    assert has_element?(view, "#invoice-read-only")

    assert has_element?(
             view,
             "#invoice-form input[name='invoice[document_number]'][value='INV-IMPORTED'][readonly]"
           )

    assert has_element?(
             view,
             "#invoice-form input[name='invoice[issued_at]'][value='2026-05-02']"
           )

    assert has_element?(view, "#invoice-form input[name='invoice[due_at]'][value='2026-05-16']")

    assert has_element?(
             view,
             "#invoice-form select[name='invoice[currency]'][disabled] option[selected][value='USD']"
           )

    assert has_element?(view, "#invoice-form", "Imported customer")
    refute has_element?(view, "#invoice-save-button")
    refute has_element?(view, "#invoice-lines-grid")
    refute has_element?(view, "#invoice-totals-panel")

    render_submit(view, "save", %{"invoice" => %{"document_number" => "REPLACED"}})
    assert has_element?(view, "#invoice-form input[value='INV-IMPORTED']")
    assert [] = Document.list_document_versions!(invoice.id, opts)
    assert Finance.get_canonical_invoice!(invoice.id, opts).document_number == "INV-IMPORTED"
  end

  test "detail explains why an invoice without history cannot be edited", %{
    conn: conn,
    invoice: invoice
  } do
    {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}")
    assert has_element?(view, "#invoice-edit-unavailable")
    refute has_element?(view, "a[href='/invoices/#{invoice.id}/edit']")
    refute has_element?(view, "a[href='/invoices/new?duplicate_from=#{invoice.id}']")
  end

  for {payload, due_date} <- [
        {%{}, "2026-05-16"},
        {%{"due_at" => ""}, "2026-05-16"},
        {%{"due_at" => "2026-05-20T12:00:00Z"}, "2026-05-20"}
      ] do
    test "editing resolves the due date from #{inspect(payload)} and the stored invoice", %{
      conn: conn,
      invoice: invoice,
      tenant: tenant
    } do
      payload =
        Map.merge(unquote(Macro.escape(payload)), %{
          "total_amount" => "100.00",
          "lines" => [
            %{"line_key" => "service", "description" => "Service", "amount" => "100.00"}
          ]
        })

      assert {:ok, _} =
               Versioning.create_version(invoice, "finance.invoice", tenant.id,
                 payload_map: payload,
                 actor: conn.assigns.actor
               )

      {:ok, detail, _} = live(conn, ~p"/invoices/#{invoice.id}")
      assert has_element?(detail, "a[href='/invoices/#{invoice.id}/edit']")

      {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/edit")
      assert has_element?(view, "#invoice-save-button:not([disabled])")
      assert has_element?(view, "#invoice-lines-grid")

      assert has_element?(
               view,
               "#invoice-form input[name='invoice[due_at]'][value='#{unquote(due_date)}']"
             )
    end
  end

  test "a missing invoice still redirects to the list", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/invoices"}}} =
             live(conn, ~p"/invoices/#{Ecto.UUID.generate()}/edit")
  end
end
