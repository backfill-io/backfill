# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.Form1099LiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  setup [:register_and_log_in_user]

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
      assert has_element?(view, "#form-1099-export-pdf", "Export PDF")
    end

    test "supports custom year and sort events", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/form-1099")

      html = render_hook(view, "year_change", %{"year" => "2025"})
      assert html =~ "Form 1099"

      html = render_hook(view, "sort", %{"column" => "total"})
      assert html =~ "Form 1099"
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
  end
end
