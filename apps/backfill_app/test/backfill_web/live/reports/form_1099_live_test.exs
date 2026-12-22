# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.Form1099LiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Platform
  alias Backfill.FinanceFixtures

  setup context do
    register_and_log_in_user(context, native_session: true)
  end

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)
    :ok
  end

  describe "Form 1099 report" do
    test "renders the authenticated report page with tabs", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/reports/form-1099")

      assert html =~ "Financial Reports"
      assert html =~ "Form 1099"
      assert html =~ "1099"
      assert has_element?(view, "#form-1099-export-csv", "Export CSV")
      assert has_element?(view, "#form-1099-csv-notice", "omits tax ID numbers")
      assert has_element?(view, "#form-1099-export-pdf", "Export PDF")
    end

    test "supports custom year and sort events", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/form-1099")

      html = render_hook(view, "year_change", %{"year" => "2025"})
      assert html =~ "Form 1099"

      html = render_hook(view, "sort", %{"column" => "total"})
      assert html =~ "Form 1099"
    end

    test "shows thresholds for the payment year and warns about unverified years", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/reports/form-1099?preset=custom&year=2026")
      assert has_element?(view, "#form-1099-thresholds", "$2,000")
      assert has_element?(view, "#form-1099-thresholds", "Royalties")
      refute has_element?(view, "#form-1099-threshold-warning")

      render_hook(view, "year_change", %{"year" => "2099"})
      assert has_element?(view, "#form-1099-threshold-warning", "unverified")

      render_hook(view, "year_change", %{"year" => "2025"})
      assert has_element?(view, "#form-1099-thresholds", "$600")
      refute has_element?(view, "#form-1099-thresholds", "$2,000")
      refute has_element?(view, "#form-1099-threshold-warning")
    end

    test "explains each category and flags incomplete TINs on marked vendors", %{
      conn: conn,
      tenant: tenant
    } do
      vendor =
        Ledger.create_canonical_vendor!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: Ecto.UUID.generate(),
            name: "Writer",
            metadata: %{"is_1099" => true, "tax_id_last4" => "0987"}
          },
          tenant: tenant.id
        )

      for {type, amount} <- [{"1099-MISC-2", "10.00"}, {"1099-NEC", "900.00"}] do
        FinanceFixtures.create_canonical_bill_payment!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: Ecto.UUID.generate(),
            vendor_id: vendor.id,
            payment_date: ~D[2026-04-15],
            payment_method: "check",
            form_1099_type: type,
            amount: Decimal.new(amount),
            currency: "USD"
          },
          tenant: tenant.id
        )
      end

      {:ok, view, _} = live(conn, ~p"/reports/form-1099?preset=custom&year=2026")
      vendor_row = "#form-1099-vendor-#{vendor.id}"
      assert has_element?(view, vendor_row, "0987 - Last four only")
      assert has_element?(view, vendor_row, "Missing TIN")
      assert has_element?(view, vendor_row, "Meets threshold")

      view |> element(vendor_row) |> render_click()
      category_rows = "#form-1099-categories-#{vendor.id} li"

      assert has_element?(
               view,
               category_rows,
               ~r/Royalties.*Threshold \$10\.00.*Meets threshold/s
             )

      assert has_element?(view, category_rows, ~r/Nonemployee compensation.*Below threshold/s)
    end

    test "downloads the PDF summary using the selected tax year", %{conn: conn, tenant: tenant} do
      {:ok, view, _} = live(conn, ~p"/reports/form-1099?preset=custom&year=2024")
      view |> element("#form-1099-export-pdf") |> render_click()
      assert_push_event(view, "download_url", %{url: url})

      download = conn |> recycle() |> get(url)
      assert "%PDF-" <> _ = response(download, 200)
      assert [header] = get_resp_header(download, "content-disposition")
      assert header =~ ~s(filename="2024-12-31 - #{tenant.name} - Form 1099 Summary.pdf")
    end

    test "exports csv for the loaded report", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/form-1099")

      html = render_click(view, "export_form_1099_csv", %{})
      assert html =~ "CSV exported"
    end

    test "rechecks export permissions and omits TINs from admin and viewer downloads", %{
      conn: conn,
      tenant: tenant,
      tenant_user: membership
    } do
      vendor =
        Ledger.create_canonical_vendor!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "vendor-with-ein",
            name: "Contractor",
            tax_id_number: "000123456",
            tax_id_type: :ein,
            metadata: %{"is_1099" => true}
          },
          tenant: tenant.id
        )

      FinanceFixtures.create_canonical_bill_payment!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: Ecto.UUID.generate(),
          vendor_id: vendor.id,
          payment_date: ~D[2027-04-15],
          payment_method: "ach",
          amount: Decimal.new("2100"),
          currency: "USD"
        },
        tenant: tenant.id
      )

      {:ok, view, _} = live(conn, ~p"/reports/form-1099?preset=custom&year=2027")
      refute render(view) =~ "000123456"
      assert has_element?(view, "#form-1099-vendor-#{vendor.id}", "**-***3456 - EIN")
      assert has_element?(view, "#form-1099-thresholds", "$2,100")

      view |> element("#form-1099-export-csv") |> render_click()
      assert_push_event(view, "download_url", %{url: url})
      admin_csv = conn |> recycle() |> get(url) |> response(200)
      assert admin_csv =~ "Contractor,,EIN"
      refute admin_csv =~ "3456"

      membership =
        Platform.update_tenant_user!(membership, %{role: :viewer},
          tenant: tenant.id,
          authorize?: false
        )

      render_click(view, "export_form_1099_csv", %{"include_full_tins" => true})
      assert_push_event(view, "download_url", %{url: viewer_url})
      assert has_element?(view, "#form-1099-csv-notice", "omits tax ID numbers")
      summary = conn |> recycle() |> get(viewer_url) |> response(200)
      assert summary =~ "Contractor,,EIN"
      refute summary =~ "3456"

      Platform.destroy_tenant_user!(membership, tenant: tenant.id, authorize?: false)
      assert render_click(view, "export_form_1099_csv", %{}) =~ "Report access expired"
      refute_push_event(view, "download_url", _)
    end
  end
end
