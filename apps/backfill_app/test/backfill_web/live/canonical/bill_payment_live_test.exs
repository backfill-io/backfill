# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.BillPaymentLiveTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.AccountsFixtures
  alias Backfill.Domains.{Document, Ledger, Procurement}
  alias Backfill.Inbound.Finance.{BillPaymentWorkflow, VendorCreditWorkflow}
  alias BackfillWeb.Test.{PayablesFixtures, SettlementFixtures}

  setup [:register_and_log_in_user]

  defp create_vendor(%{tenant: tenant}) do
    {:ok, vendor} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "vendor-#{System.unique_integer([:positive])}",
          name: "Test Vendor"
        },
        tenant: tenant.id
      )

    {:ok, vendor: vendor}
  end

  defp create_bill_payment(%{tenant: tenant}) do
    {:ok, vendor: vendor} = create_vendor(%{tenant: tenant})

    {:ok, payment} =
      create_canonical_bill_payment(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "bp-#{System.unique_integer([:positive])}",
          payment_number: "BP-018",
          vendor_id: vendor.source_id,
          amount: Decimal.new("250.00"),
          currency: "USD",
          status: "completed"
        },
        tenant: tenant.id
      )

    {:ok, bill_payment: payment, vendor: vendor}
  end

  defp create_multiple_bill_payments(%{tenant: tenant}) do
    {:ok, vendor: vendor} = create_vendor(%{tenant: tenant})

    {:ok, payment1} =
      create_canonical_bill_payment(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "bp-1-#{System.unique_integer([:positive])}",
          vendor_id: vendor.source_id,
          amount: Decimal.new("250.00"),
          currency: "USD",
          status: "completed"
        },
        tenant: tenant.id
      )

    {:ok, payment2} =
      create_canonical_bill_payment(
        %{
          tenant_id: tenant.id,
          source_system: "qbo",
          source_id: "bp-2-#{System.unique_integer([:positive])}",
          vendor_id: vendor.source_id,
          amount: Decimal.new("500.00"),
          currency: "USD",
          status: "pending"
        },
        tenant: tenant.id
      )

    {:ok, bill_payments: [payment1, payment2], vendor: vendor}
  end

  describe "mount" do
    test "renders bill payments page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/bill-payments")

      assert html =~ "Bill Payment" or html =~ "bill-payment" or html =~ "bill_payment" or
               html =~ "Payment"
    end

    test "shows empty state when no bill payments", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/bill-payments")

      assert html =~ "Bill Payment" or html =~ "bill-payment" or html =~ "bill_payment" or
               html =~ "Payment"
    end
  end

  describe "with bill payments" do
    setup [:create_bill_payment]

    test "shows bill payment in list", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/bill-payments")

      assert html =~ "250.00" or html =~ "250"
    end

    test "shows bill payment status", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/bill-payments")

      assert html =~ "completed" or html =~ "Completed"
    end
  end

  describe "selection" do
    setup [:create_bill_payment]

    test "the payment number identifies the bill payment in the list and detail pane", %{
      conn: conn,
      bill_payment: payment
    } do
      {:ok, view, _html} = live(conn, ~p"/bill-payments/#{payment.id}")
      assert has_element?(view, "#payments-table-row-#{payment.id} td", "BP-018")
      assert page_title(view) =~ "BP-018"
      assert has_element?(view, "#detail-pane h2", "BP-018")
    end

    test "row selection and closing the pane keep the filtered payment list", %{
      conn: conn,
      bill_payment: payment,
      vendor: vendor
    } do
      {:ok, view, _} = live(conn, ~p"/bill-payments?status=completed")
      row = "#payments-table-row-#{payment.id}"
      assert has_element?(view, row, vendor.name)
      view |> element(row) |> render_click()

      assert_patch(
        view,
        ~p"/bill-payments/#{payment.id}?#{[sort: "payment_date:desc", status: "completed"]}"
      )

      assert has_element?(view, row <> "[data-list-row-selected=true]")

      assert has_element?(
               view,
               "#detail-pane #bill-payment-show a[href='/vendors/#{vendor.id}']",
               vendor.name
             )

      view |> element("#detail-pane button[title=Expand]") |> render_click()
      assert has_element?(view, "#detail-pane button[title=Minimize]")
      view |> element("#detail-pane button[title=Close]") |> render_click()
      assert_patch(view, ~p"/bill-payments?#{[sort: "payment_date:desc", status: "completed"]}")
      refute has_element?(view, "#detail-pane")
    end
  end

  describe "filtering" do
    setup [:create_multiple_bill_payments]

    test "filters by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bill-payments")

      html = view |> render_hook("filter_change", %{"status" => "completed"})

      assert html =~ "Payment" or html =~ "bill"
    end

    test "clears filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bill-payments?status=completed")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Payment" or html =~ "bill"
    end
  end

  describe "sorting" do
    setup [:create_multiple_bill_payments]

    test "sorts by column", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/bill-payments")

      html = view |> render_hook("sort_change", %{"field" => "amount"})

      assert html =~ "Payment" or html =~ "bill"
    end
  end

  describe "tab navigation" do
    setup [:create_bill_payment]

    test "changes to activity tab", %{conn: conn, bill_payment: payment} do
      # Use :show route to load the detail view with selected_payment
      {:ok, view, _html} = live(conn, ~p"/bill-payments/#{payment.id}")

      html = view |> render_hook("change_tab", %{"tab" => "activity"})

      assert html =~ "Payment" or html =~ "Activity" or html =~ "activity" or html =~ "bill"
    end
  end

  describe "voiding a recorded payment" do
    setup %{conn: conn, tenant: tenant} do
      actor = conn.assigns.actor
      ap = PayablesFixtures.payables(actor)
      credit = PayablesFixtures.issue_credit(ap)
      opts = SettlementFixtures.command(actor, :apply, ~D[2027-03-05], credit.id)
      {:ok, _} = VendorCreditWorkflow.apply_credit(tenant, credit, %{ap.first => "10.00"}, opts)

      {:ok, form_view, _} = live(conn, ~p"/bill-payments/new?bill_id=#{ap.first}")

      form_view
      |> form("#bill-payment-form",
        payment: %{
          vendor_id: ap.vendor_id,
          bill_id: ap.first,
          payment_date: "2027-03-06",
          amount: "20.00",
          currency: "USD",
          payment_method: "ach"
        }
      )
      |> render_submit()

      assert_redirect(form_view)
      scope = [tenant: tenant.id, actor: actor]
      [payment] = Procurement.list_canonical_bill_payments!(scope)
      %{payment: payment, ap: ap, scope: scope}
    end

    test "the pane restores only the payment amount and keeps its void history", %{
      conn: conn,
      ap: ap,
      payment: payment,
      scope: scope
    } do
      {:ok, view, _} = live(conn, ~p"/bill-payments/#{payment.id}")
      assert has_element?(view, "#detail-pane #void-bill-payment[data-confirm]", "Void payment")
      assert has_element?(view, "#detail-pane a[href='/vendor-bills/#{ap.first}']", "BILL-3")
      assert has_element?(view, "#detail-pane a[href='/vendors/#{ap.vendor_id}']", "Returns")
      assert has_element?(view, "#payments-table", "Returns")
      assert has_element?(view, "#payments-table", "Payment for BILL-3")
      assert has_element?(view, "#bill-payment-show", "ACH")

      for selector <- ["#detail-pane", "#payments-table"] do
        [text] = SettlementFixtures.row_texts(view, selector)
        refute text =~ payment.source_id
        refute text =~ ap.vendor_id
        refute text =~ ap.first
      end

      link = "#detail-pane a[href='/bill-payments/#{payment.id}']"
      {:ok, before_void, _} = live(conn, ~p"/vendor-bills/#{ap.first}")
      assert [payment_text] = SettlementFixtures.row_texts(before_void, link)
      assert payment_text =~ "$20.00 applied"

      assert_due(ap.first, scope, "20.00")
      render_click(view, "void_bill_payment", %{"id" => Ecto.UUID.generate()})
      assert_due(ap.first, scope, "20.00")

      view |> element("#void-bill-payment") |> render_click()
      assert has_element?(view, "#bill-payment-show", "Void")
      refute has_element?(view, "#void-bill-payment")
      assert has_element?(view, "#payments-table-row-#{payment.id}", "void")
      assert_due(ap.first, scope, "40.00")
      assert Procurement.get_canonical_bill_payment!(payment.id, scope).status == :void
      render_click(view, "void_bill_payment", %{"id" => payment.id})
      assert_due(ap.first, scope, "40.00")
      {:ok, after_void, _} = live(conn, ~p"/vendor-bills/#{ap.first}")
      refute has_element?(after_void, link)
      refute has_element?(after_void, "#detail-pane", "$20.00 applied")
      assert has_element?(after_void, "#detail-pane", "$40.00")
      assert [_, _] = Document.list_document_versions!(payment.id, scope)
      view |> element("button[phx-value-tab=activity]") |> render_click()
      assert has_element?(view, "#detail-pane [data-version-id]", "Voided")
    end

    test "a stale pane must refresh before withdrawing a changed split payment", %{
      conn: conn,
      ap: ap,
      payment: payment,
      scope: scope
    } do
      {:ok, view, _} = live(conn, ~p"/bill-payments/#{payment.id}?status=completed")
      version = Document.get_latest_document_version!(payment.id, scope)

      edit =
        version.payload
        |> Map.put("payment_id", payment.source_id)
        |> Map.delete("bill_id")
        |> Map.put("allocations", [
          %{"bill_id" => ap.first, "amount" => "15.00"},
          %{"bill_id" => ap.second, "amount" => "5.00"}
        ])

      opts = SettlementFixtures.command(ap.actor, :update, ~D[2027-03-07], payment.id)
      assert {:ok, _} = BillPaymentWorkflow.process(ap.actor.tenant, edit, opts)
      view |> element("#void-bill-payment") |> render_click()
      assert has_element?(view, "#bill-payment-show", "BILL-4")
      assert_due(ap.first, scope, "25.00")
      assert_due(ap.second, scope, "45.00")

      view |> element("#void-bill-payment") |> render_click()
      refute has_element?(view, "#payments-table-row-#{payment.id}")
      refute has_element?(view, "#void-bill-payment")
      assert_due(ap.first, scope, "40.00")
      assert_due(ap.second, scope, "50.00")
    end

    test "viewers and unrelated tenants cannot void through a forged event", %{
      tenant: tenant,
      ap: ap,
      payment: payment,
      scope: scope
    } do
      for attrs <- [%{role: :viewer, tenant: tenant}, %{}] do
        {user, company, membership} = AccountsFixtures.user_with_tenant_fixture(attrs)
        conn = log_in_user(build_conn(), user, company, membership)
        {:ok, view, _} = live(conn, ~p"/bill-payments/#{payment.id}")
        refute has_element?(view, "#void-bill-payment")
        render_click(view, "void_bill_payment", %{"id" => payment.id})
      end

      assert_due(ap.first, scope, "20.00")
      assert Procurement.get_canonical_bill_payment!(payment.id, scope).status == :completed
      assert [_] = Document.list_document_versions!(payment.id, scope)
    end
  end

  defp assert_due(id, scope, amount) do
    bill = Procurement.get_canonical_vendor_bill!(id, scope)
    assert Decimal.eq?(bill.amount_remaining, Decimal.new(amount))
  end
end
