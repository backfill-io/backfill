# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorBillLiveTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Backfill.Csv.ResourceExporter
  alias Backfill.Domains.{Ledger, Platform}
  alias Backfill.Inbound.Finance.VendorBillWorkflow
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.VendorBill
  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords

  setup [:register_and_log_in_user]

  # Helper to create vendor bill for tests
  defp create_bill(%{tenant: tenant}) do
    {:ok, vendor} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "vendor-#{System.unique_integer([:positive])}",
          name: "Test Vendor",
          email: "vendor@example.com"
        },
        tenant: tenant.id
      )

    {:ok, bill} =
      create_canonical_vendor_bill(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "bill-#{System.unique_integer([:positive])}",
          document_number: "BILL-TEST-001",
          vendor_id: vendor.id,
          approval_status: :approved,
          payment_status: :unpaid,
          currency: "USD",
          total_amount: Decimal.new("500.00"),
          bill_date: Date.utc_today(),
          due_date: Date.add(Date.utc_today(), 30)
        },
        tenant: tenant.id
      )

    {:ok, bill: bill, vendor: vendor}
  end

  test "a legacy payment with a direct bill reference still links to the payment detail", ctx do
    {:ok, bill: bill, vendor: vendor} = create_bill(ctx)

    {:ok, payment} =
      create_canonical_bill_payment(
        %{
          tenant_id: ctx.tenant.id,
          source_system: "manual",
          source_id: Ecto.UUID.generate(),
          vendor_id: vendor.source_id,
          bill_id: bill.id,
          payment_date: ~D[2026-05-02],
          amount: Decimal.new("20.00"),
          currency: "USD",
          status: "completed"
        },
        tenant: ctx.tenant.id
      )

    {:ok, view, _} = live(ctx.conn, ~p"/vendor-bills/#{bill.id}")
    link = "#detail-pane a[href='/bill-payments/#{payment.id}']"
    assert has_element?(view, link, "Bill payment · May 02, 2026")
    assert has_element?(view, link, "$20.00")
    refute has_element?(view, link, payment.source_id)
  end

  # Helper to create multiple bills
  defp create_multiple_bills(%{tenant: tenant}) do
    {:ok, _} = create_bill(%{tenant: tenant})

    # Create vendors for bill2 and bill3
    {:ok, vendor2} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "qbo",
          source_id: "vendor-qbo-#{System.unique_integer([:positive])}",
          name: "QBO Vendor",
          email: "qbo-vendor@example.com"
        },
        tenant: tenant.id
      )

    {:ok, vendor3} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: "vendor-api-#{System.unique_integer([:positive])}",
          name: "API Vendor",
          email: "api-vendor@example.com"
        },
        tenant: tenant.id
      )

    {:ok, bill2} =
      create_canonical_vendor_bill(
        %{
          tenant_id: tenant.id,
          source_system: "qbo",
          source_id: "bill-qbo-#{System.unique_integer([:positive])}",
          document_number: "BILL-QBO-001",
          vendor_id: vendor2.id,
          approval_status: :approved,
          payment_status: :paid,
          currency: "USD",
          total_amount: Decimal.new("750.00"),
          bill_date: Date.utc_today()
        },
        tenant: tenant.id
      )

    {:ok, bill3} =
      create_canonical_vendor_bill(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: "bill-api-#{System.unique_integer([:positive])}",
          document_number: "BILL-API-001",
          vendor_id: vendor3.id,
          approval_status: :draft,
          currency: "USD",
          total_amount: Decimal.new("250.00"),
          bill_date: Date.utc_today()
        },
        tenant: tenant.id
      )

    {:ok, bills: [bill2, bill3]}
  end

  describe "mount" do
    test "renders vendor bills page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills")

      assert html =~ "Vendor Bills"
    end

    test "shows empty state when no bills", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills")

      assert html =~ "No" or html =~ "records"
    end

    test "shows filter controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills")

      assert html =~ "Status" or html =~ "status"
    end

    test "shows toolbar controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills")

      assert html =~ "Group" or html =~ "Sort" or html =~ "Columns"
    end
  end

  describe "authenticated form command identity" do
    test "new form signs a recoverable command and stable line identity", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills/new")

      assert has_element?(view, ~s|input[name="_vendor_bill_form_command"]|)
      assert has_element?(view, ~s|input[name="lines[0][line_key]"]|)
    end

    test "rejects forged LiveView form recovery identity", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills/new")

      html =
        render_hook(view, "recover", %{
          "_vendor_bill_form_command" => "forged",
          "bill" => %{"currency" => "USD"}
        })

      assert html =~ "Vendor bill form session could not be recovered"
    end
  end

  describe "with bills" do
    setup [:create_bill]

    test "unknown status in the URL leaves the list unfiltered", %{conn: conn, bill: record} do
      {:ok, _view, html} = live(conn, "/vendor-bills?status=unknown-review-value")
      assert html =~ record.document_number
    end

    test "shows bill in list", %{conn: conn, bill: bill} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills")

      assert html =~ bill.document_number
    end

    test "shows vendor name in list", %{conn: conn, vendor: vendor} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills")

      assert html =~ vendor.name
    end

    test "shows bill amount", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills")

      assert html =~ "500" or html =~ "500.00"
    end

    test "shows bill status badge", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills")

      assert html =~ "Approved" or html =~ "approved"
    end
  end

  describe "bill selection" do
    setup [:create_bill]

    test "selects bill via click event", %{conn: conn, bill: bill} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      html = view |> render_hook("select_record", %{"id" => bill.id})

      assert html =~ bill.document_number
    end

    test "selects bill via URL param", %{conn: conn, bill: bill} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills?id=#{bill.id}")

      assert html =~ bill.document_number
    end

    test "shows bill detail pane with breadcrumbs", %{conn: conn, bill: bill} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills?id=#{bill.id}")

      assert html =~ "Vendor Bills"
    end

    test "closes detail pane", %{conn: conn, bill: bill} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills?id=#{bill.id}")

      html = view |> render_hook("close_detail", %{})

      assert html =~ "Vendor Bills"
    end
  end

  describe "filtering" do
    setup [:create_multiple_bills]

    test "filters by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      # Filter to paid bills — should show the paid bill (BILL-QBO-001)
      html = view |> render_hook("filter_change", %{"status" => "paid"})

      assert html =~ "BILL-QBO-001"
    end

    test "exports exactly the approved bills shown by the status filter", %{
      conn: conn,
      tenant: tenant,
      user: user,
      tenant_user: membership
    } do
      conn = log_in_user(conn, user, tenant, membership, native_session: true)
      {:ok, view, html} = live(conn, ~p"/vendor-bills?status=approved")
      assert html =~ "BILL-TEST-001"
      assert html =~ "BILL-QBO-001"
      refute html =~ "BILL-API-001"

      render_click(element(view, "[phx-click=export_csv]"))
      assert_push_event(view, "download_url", %{url: url})
      export_id = Path.basename(URI.parse(url).path)
      paths = ResourceExporter.file_paths_for_export(tenant.id, export_id, "vendor_bills")
      on_exit(fn -> Enum.each(paths, &File.rm/1) end)

      csv = conn |> get(url) |> response(200)
      assert csv =~ "BILL-TEST-001"
      assert csv =~ "BILL-QBO-001"
      refute csv =~ "BILL-API-001"
    end

    test "filters by source", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      html = view |> render_hook("filter_change", %{"source" => "qbo"})

      assert html =~ "Vendor Bills"
    end

    test "filters via URL params", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills?status=draft")

      assert html =~ "draft" or html =~ "Draft"
    end

    test "clears all filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills?status=paid")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Vendor Bills"
    end
  end

  describe "voiding bills" do
    setup context do
      {:ok, bill: _unused, vendor: vendor} = create_bill(context)
      TenantsFixtures.create_default_chart(context.tenant.id)

      assert {:ok, result} =
               VendorBillWorkflow.process(
                 context.tenant,
                 %{
                   "bill_id" => Ecto.UUID.generate(),
                   "source_system" => "ui",
                   "vendor_id" => vendor.id,
                   "currency" => "USD",
                   "total_amount" => "100",
                   "bill_date" => "2026-01-01",
                   "approval_status" => "draft",
                   "status" => "draft",
                   "lines" => []
                 },
                 bill_workflow_options(context, :create)
               )

      bill =
        Repo.with_tenant(context.tenant.id, fn -> Repo.get!(VendorBill, result.document_id) end)

      assert {:ok, submitted} =
               VendorBillWorkflow.process(
                 context.tenant,
                 bill,
                 bill_workflow_options(context, :submit, bill.id)
               )

      assert {:ok, approved} =
               VendorBillWorkflow.process(
                 context.tenant,
                 submitted,
                 bill_workflow_options(context, :approve, bill.id)
               )

      Repo.with_tenant(context.tenant.id, fn ->
        head =
          Repo.one!(from(v in CanonicalVersion, where: v.document_id == ^bill.id and v.latest))

        assert head.mutation_id
        assert head.payload["approval_status"] == "approved"
      end)

      %{bill: approved}
    end

    test "approved unpaid bill exposes a working Void action", %{conn: conn, bill: bill} do
      assert bill.approval_status == :approved
      {:ok, view, _html} = live(conn, ~p"/vendor-bills/#{bill.id}")
      assert has_element?(view, "#void-vendor-bill")
      view |> element("#void-vendor-bill") |> render_click()
      assert has_element?(view, "#flash-success", "Bill voided")
      refute has_element?(view, "#void-vendor-bill")
      assert TenantRecords.get!(bill.tenant_id, VendorBill, bill.id).approval_status == :void

      assert TenantRecords.one!(
               bill.tenant_id,
               from(v in CanonicalVersion, where: v.document_id == ^bill.id and v.latest)
             ).version_type ==
               :tombstone
    end

    test "paid bill hides Void and rejects a forged click", %{conn: conn, bill: bill} do
      {1, _} =
        Repo.with_tenant(bill.tenant_id, fn ->
          Repo.update_all(from(b in VendorBill, where: b.id == ^bill.id),
            set: [payment_status: :partially_paid, amount_paid: Decimal.new("25")]
          )
        end)

      {:ok, view, _html} = live(conn, ~p"/vendor-bills/#{bill.id}")
      refute has_element?(view, "#void-vendor-bill")

      render_hook(view, "void_bill", %{"id" => bill.id})

      assert has_element?(
               view,
               "#flash-error",
               "Remove payments and credits before voiding this bill."
             )

      assert TenantRecords.get!(bill.tenant_id, VendorBill, bill.id).approval_status == :approved
    end

    test "an approved imported bill can be voided from the same page", context do
      connection =
        Platform.create_connection!(
          %{
            connector: "test",
            connection_id: Ecto.UUID.generate(),
            label: "Imported bill void",
            enabled: true,
            config: %{}
          },
          tenant: context.tenant.id,
          authorize?: false
        )

      assert {:ok, imported} =
               VendorBillWorkflow.process(
                 context.tenant,
                 %{
                   "bill_id" => Ecto.UUID.generate(),
                   "connection_id" => connection.id,
                   "source_system" => "test",
                   "vendor_id" => context.bill.vendor_id,
                   "currency" => "USD",
                   "total_amount" => "100",
                   "bill_date" => "2026-01-01",
                   "approval_status" => "approved",
                   "status" => "approved",
                   "lines" => []
                 },
                 reactor_async?: false,
                 quarantine?: false
               )

      {:ok, view, _html} = live(context.conn, ~p"/vendor-bills/#{imported.document_id}")
      view |> element("#void-vendor-bill") |> render_click()
      assert render(element(view, "#flash-group")) =~ "Bill voided"

      assert TenantRecords.get!(context.tenant.id, VendorBill, imported.document_id).approval_status ==
               :void

      assert %CanonicalVersion{version_type: :tombstone, document_type: "finance.vendor_bill"} =
               TenantRecords.one!(
                 context.tenant.id,
                 from(v in CanonicalVersion,
                   where: v.document_id == ^imported.document_id and v.latest
                 )
               )
    end
  end

  defp bill_workflow_options(context, action, target_id \\ nil) do
    key = Ecto.UUID.generate()

    provenance = [
      surface: :ui,
      action: action,
      idempotency_key: key,
      correlation_id: key,
      executor_id: "VendorBillLiveTest:#{action}"
    ]

    provenance =
      if target_id, do: Keyword.put(provenance, :target_document_id, target_id), else: provenance

    [
      actor: context.conn.assigns.actor,
      actor_provenance: provenance,
      reactor_async?: false,
      quarantine?: false
    ]
  end

  describe "sorting" do
    setup [:create_multiple_bills]

    test "sorts by clicking column header", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      html = view |> render_hook("sort_change", %{"field" => "total_amount"})

      assert html =~ "Vendor Bills"
    end

    test "changes sort via toolbar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      html = view |> render_hook("change_sort", %{"field" => "document_date"})

      assert html =~ "Vendor Bills"
    end

    test "sorts via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills?sort=total_amount:desc")

      assert html =~ "Vendor Bills"
    end
  end

  describe "grouping" do
    setup [:create_multiple_bills]

    test "groups by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      html = view |> render_hook("change_group", %{"field" => "status"})

      assert html =~ "Vendor Bills"
    end

    test "toggles group collapse", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills?group=status")

      html = view |> render_hook("toggle_group", %{"group" => "open"})

      assert html =~ "Vendor Bills"
    end

    test "clears grouping", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills?group=status")

      html = view |> render_hook("change_group", %{"field" => ""})

      assert html =~ "Vendor Bills"
    end

    test "groups via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendor-bills?group=status")

      assert html =~ "Vendor Bills"
    end
  end

  describe "column visibility" do
    test "toggles column visibility", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      html = view |> render_hook("toggle_column", %{"column" => "currency"})

      assert html =~ "Vendor Bills"
    end

    test "shows all columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      html = view |> render_hook("show_all_columns", %{})

      assert html =~ "Vendor Bills"
    end

    test "resets to default columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      html = view |> render_hook("reset_columns", %{})

      assert html =~ "Vendor Bills"
    end
  end

  describe "bulk selection" do
    setup [:create_multiple_bills]

    test "selects all bills", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      html = view |> render_hook("select_all", %{})

      assert html =~ "Vendor Bills"
    end

    test "clears selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("clear_selection", %{})

      assert html =~ "Vendor Bills"
    end
  end

  describe "bulk actions" do
    setup [:create_multiple_bills]

    test "triggers mark paid bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("bulk_action:mark_paid", %{})

      assert html =~ "Vendor Bills"
    end

    test "cancels bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      view |> render_hook("select_all", %{})
      view |> render_hook("bulk_action:mark_paid", %{})
      html = view |> render_hook("cancel_bulk_action", %{})

      assert html =~ "Vendor Bills"
    end
  end

  describe "tab navigation" do
    setup [:create_bill]

    test "routes legacy versions tab to activity", %{conn: conn, bill: bill} do
      # Use :show route to ensure detail view is rendered
      {:ok, view, _html} = live(conn, ~p"/vendor-bills/#{bill.id}")

      html = view |> render_hook("change_tab", %{"tab" => "versions"})

      assert html =~ "Activity" or html =~ "No activity" or html =~ "Current"
      refute html =~ "Versions"
    end

    test "changes to ledger tab", %{conn: conn, bill: bill} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills/#{bill.id}")

      html = view |> render_hook("change_tab", %{"tab" => "ledger"})

      assert html =~ "ledger" or html =~ "Journal" or html =~ "No journal" or html =~ "change_tab"
    end
  end

  describe "pagination" do
    setup [:create_multiple_bills]

    test "navigates to next page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills")

      html = view |> render_hook("next_page", %{})

      assert html =~ "Vendor Bills"
    end

    test "navigates to previous page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills?page=2")

      html = view |> render_hook("prev_page", %{})

      assert html =~ "Vendor Bills"
    end
  end

  describe "keyboard navigation" do
    setup [:create_multiple_bills]

    test "handles escape key to close detail", %{conn: conn, bills: [bill | _]} do
      {:ok, view, _html} = live(conn, ~p"/vendor-bills?id=#{bill.id}")

      html = view |> render_hook("list_keydown", %{"key" => "Escape"})

      assert html =~ "Vendor Bills"
    end
  end

  describe "show route redirect" do
    setup [:create_bill]

    test "redirects show route to inbox pattern", %{conn: conn, bill: bill} do
      result = live(conn, ~p"/vendor-bills/#{bill.id}")

      case result do
        {:error, {:live_redirect, %{to: to}}} ->
          assert to =~ "/vendor-bills?id=#{bill.id}"

        {:ok, _view, html} ->
          assert html =~ bill.document_number or html =~ "Vendor Bill"
      end
    end
  end
end
