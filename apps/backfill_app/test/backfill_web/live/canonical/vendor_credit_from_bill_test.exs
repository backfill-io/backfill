# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorCreditFromBillTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Backfill.AccountsFixtures
  alias Backfill.Domains.{Document, Ledger, Procurement}
  alias BackfillWeb.Test.PayablesFixtures

  setup [:register_and_log_in_user]

  setup %{conn: conn, tenant: tenant} do
    actor = conn.assigns.actor
    %{ap: PayablesFixtures.payables(actor), opts: [tenant: tenant.id, actor: actor]}
  end

  test "a credit inherits the bill and immediately reduces only its balance", %{
    conn: conn,
    ap: ap,
    opts: opts
  } do
    {:ok, bill, _} = live(conn, ~p"/vendor-bills/#{ap.first}")
    path = ~p"/vendor-credits/new?from_bill=#{ap.first}"

    assert has_element?(
             bill,
             ~s(.dropdown-content #create-vendor-credit[href="#{path}"]),
             "Create Credit"
           )

    {:ok, editor, _} = live(conn, path)
    assert has_element?(editor, "#detail-pane", "BILL-3")
    assert has_element?(editor, "#detail-pane", "Returns")
    refute has_element?(editor, ~s(input[name="lines[0][amount]"]))

    editor
    |> form("#vendor-credit-form",
      vendor_credit: %{amount: "12.50", description: "Price adjustment"}
    )
    |> render_submit()

    assert_redirect(editor, ~p"/vendor-bills/#{ap.first}")
    [credit] = Procurement.list_canonical_vendor_credits!(opts)
    assert credit.vendor_id == ap.vendor_id
    assert credit.currency == "USD"
    assert credit.credit_date == Date.utc_today()
    assert credit.description == "Price adjustment"
    assert credit.approval_status == :approved
    assert credit.application_status == :applied
    assert Decimal.equal?(credit.amount_applied, "12.50")
    assert Decimal.equal?(credit.amount_remaining, 0)
    version = Document.get_latest_document_version!(credit.id, opts)
    assert version.payload["bill_id"] == ap.first
    assert [line] = version.payload["lines"]
    assert line["account_id"] == ap.account_id
    assert Decimal.equal?(line["amount"], "12.50")

    assert_due(ap.first, opts, "37.50")
    assert_due(ap.second, opts, "50.00")
    {:ok, updated, _} = live(conn, ~p"/vendor-bills/#{ap.first}")
    assert has_element?(updated, "#create-vendor-credit")
    assert has_element?(updated, ~s(a[href="/vendor-credits/#{credit.id}"]), "$12.50 applied")
  end

  test "detailed mode uses the edited amount and keeps the bill account", %{
    conn: conn,
    ap: ap,
    opts: opts
  } do
    {:ok, editor, _} = live(conn, ~p"/vendor-credits/new?from_bill=#{ap.first}")
    editor |> element("#credit-line-toggle") |> render_click()
    refute has_element?(editor, ~s(input[name="vendor_credit[amount]"]))

    editor
    |> form("#vendor-credit-form", %{
      "lines" => %{"0" => %{"description" => "Service adjustment", "amount" => "8.25"}}
    })
    |> render_submit()

    assert_redirect(editor, ~p"/vendor-bills/#{ap.first}")
    [credit] = Procurement.list_canonical_vendor_credits!(opts)
    assert Decimal.equal?(credit.total_amount, "8.25")
    version = Document.get_latest_document_version!(credit.id, opts)
    assert [line] = version.payload["lines"]
    assert line["description"] == "Service adjustment"
    assert line["account_id"] == ap.account_id
    assert_due(ap.first, opts, "41.75")
  end

  test "a split bill only credits rows with amounts and keeps their original accounts", %{
    conn: conn,
    ap: ap,
    opts: opts
  } do
    [shipping] = Ledger.get_account_by_slot!("shipping_cost", opts)

    lines = [
      %{
        "line_key" => "service",
        "line_type" => "service",
        "description" => "Service",
        "account_id" => ap.account_id,
        "amount" => "40.00"
      },
      %{
        "line_key" => "shipping",
        "line_type" => "service",
        "description" => "Delivery",
        "account_id" => shipping.id,
        "amount" => "10.00"
      }
    ]

    id = PayablesFixtures.issue_bill(ap, "BILL-5", %{"lines" => lines})
    {:ok, editor, _} = live(conn, ~p"/vendor-credits/new?from_bill=#{id}")
    refute has_element?(editor, "#bill-credit-amount")
    refute has_element?(editor, "#credit-line-toggle")
    assert has_element?(editor, ~s(input[name="lines[1][account_id]"][value="#{shipping.id}"]))

    editor
    |> form("#vendor-credit-form", %{"lines" => %{"1" => %{"amount" => "7.25"}}})
    |> render_submit()

    assert_redirect(editor, ~p"/vendor-bills/#{id}")

    [credit] = Procurement.list_canonical_vendor_credits!(opts)
    assert Decimal.equal?(credit.total_amount, "7.25")
    [line] = Document.get_latest_document_version!(credit.id, opts).payload["lines"]
    assert line["account_id"] == shipping.id
    assert line["description"] == "Delivery"
    assert_due(id, opts, "42.75")
  end

  test "the bill amount and reason survive switching between simple and detailed modes", %{
    conn: conn,
    ap: ap
  } do
    {:ok, editor, _} = live(conn, ~p"/vendor-credits/new?from_bill=#{ap.first}")

    editor
    |> form("#vendor-credit-form", vendor_credit: %{amount: "8.25", description: "Adjustment"})
    |> render_change()

    assert has_element?(editor, "#vendor-credit-form", "$41.75")
    editor |> element("#credit-line-toggle") |> render_click()
    assert has_element?(editor, ~s(input[name="lines[0][amount]"][value="8.25"]))

    editor
    |> form("#vendor-credit-form", %{"lines" => %{"0" => %{"amount" => "9.50"}}})
    |> render_change()

    editor |> element("#credit-line-toggle") |> render_click()
    assert has_element?(editor, ~s(#bill-credit-amount[value="9.50"]))
    assert has_element?(editor, ~s(#bill-credit-reason[value="Adjustment"]))
  end

  test "an approval policy change while the editor is open requires review", %{
    conn: conn,
    tenant: tenant,
    ap: ap,
    opts: opts
  } do
    {:ok, editor, _} = live(conn, ~p"/vendor-credits/new?from_bill=#{ap.first}")
    {:ok, _} = Backfill.Tenants.update_tenant(tenant, %{posting_mode: :require_approval})
    submit_credit(editor, "10.00")
    assert has_element?(editor, "#bill-credit-error", "approval settings have changed")
    assert [] = Procurement.list_canonical_vendor_credits!(opts)
    assert_due(ap.first, opts, "50.00")
  end

  test "a tenant requiring approval gets a draft without a bill settlement", %{
    conn: conn,
    tenant: tenant,
    ap: ap,
    opts: opts
  } do
    {:ok, _} = Backfill.Tenants.update_tenant(tenant, %{posting_mode: :require_approval})
    {:ok, editor, _} = live(conn, ~p"/vendor-credits/new?from_bill=#{ap.first}")
    submit_credit(editor, "10.00")

    [credit] = Procurement.list_canonical_vendor_credits!(opts)
    assert_redirect(editor, ~p"/vendor-credits/#{credit.id}")
    assert credit.approval_status == :draft
    assert credit.application_status == :open
    assert Decimal.equal?(credit.amount_remaining, 10)
    assert Decimal.equal?(credit.amount_applied, 0)
    assert Document.get_latest_document_version!(credit.id, opts).payload["bill_id"] == ap.first
    assert_due(ap.first, opts, "50.00")
  end

  test "invalid, over-precise and excessive credits leave the bill and credits unchanged", %{
    conn: conn,
    ap: ap,
    opts: opts
  } do
    {:ok, editor, _} = live(conn, ~p"/vendor-credits/new?from_bill=#{ap.first}")

    for amount <- ["", "0", "-1", "3.001", "50.01", "12abc", "NaN"] do
      submit_credit(editor, amount)
      assert has_element?(editor, "#bill-credit-error")
    end

    assert [] = Procurement.list_canonical_vendor_credits!(opts)
    assert_due(ap.first, opts, "50.00")
  end

  test "invalid rates, zero amounts and unrecognized accounts cannot create a detailed credit", %{
    conn: conn,
    ap: ap,
    opts: opts
  } do
    {:ok, editor, _} = live(conn, ~p"/vendor-credits/new?from_bill=#{ap.first}")
    editor |> element("#credit-line-toggle") |> render_click()

    for fields <- [
          %{"rate" => "12abc"},
          %{"rate" => "8", "amount" => "0"},
          %{"amount" => "1", "account_id" => Ecto.UUID.generate()}
        ] do
      editor |> form("#vendor-credit-form") |> render_submit(%{"lines" => %{"0" => fields}})
      assert has_element?(editor, "#bill-credit-error")
    end

    assert [] = Procurement.list_canonical_vendor_credits!(opts)
    assert_due(ap.first, opts, "50.00")
  end

  test "a stale form cannot credit a bill already settled in another tab", %{
    conn: conn,
    ap: ap,
    opts: opts
  } do
    path = ~p"/vendor-credits/new?from_bill=#{ap.first}"
    {:ok, stale, _} = live(conn, path)
    {:ok, current, _} = live(conn, path)
    submit_credit(current, "50.00")
    assert_redirect(current, ~p"/vendor-bills/#{ap.first}")

    submit_credit(stale, "1.00")
    assert has_element?(stale, "#bill-credit-error")
    assert [_] = Procurement.list_canonical_vendor_credits!(opts)
    assert_due(ap.first, opts, "0.00")

    {:ok, settled, _} = live(conn, ~p"/vendor-bills/#{ap.first}")
    refute has_element?(settled, "#create-vendor-credit")
    duplicate = ~p"/vendor-bills/new?duplicate_from=#{ap.first}"
    assert has_element?(settled, ~s(.dropdown-content a[href="#{duplicate}"]), "Duplicate")
    assert {:error, {:live_redirect, %{to: "/vendor-bills"}}} = live(conn, path)
  end

  test "the bill URL grants no access to viewers or other tenants", %{tenant: tenant, ap: ap} do
    for attrs <- [%{tenant: tenant, role: :viewer}, %{}] do
      {user, company, membership} = AccountsFixtures.user_with_tenant_fixture(attrs)
      conn = log_in_user(build_conn(), user, company, membership)
      {:ok, bill, _} = live(conn, ~p"/vendor-bills/#{ap.first}")
      refute has_element?(bill, "#create-vendor-credit")
      refute has_element?(bill, ~s(a[href="/vendor-bills/new?duplicate_from=#{ap.first}"]))

      assert {:error, {:live_redirect, %{to: "/vendor-bills"}}} =
               live(conn, ~p"/vendor-credits/new?from_bill=#{ap.first}")
    end
  end

  test "simple mode ignores forged bill, vendor, currency and accounting fields", %{
    conn: conn,
    ap: ap,
    opts: opts
  } do
    {:ok, editor, _} = live(conn, ~p"/vendor-credits/new?from_bill=#{ap.first}")

    editor
    |> form("#vendor-credit-form")
    |> render_submit(%{
      "vendor_credit" => %{
        "amount" => "15.00",
        "total_amount" => "40.00",
        "bill_id" => ap.second,
        "vendor_id" => Ecto.UUID.generate(),
        "currency" => "EUR"
      },
      "lines" => %{"0" => %{"account_id" => Ecto.UUID.generate(), "amount" => "40.00"}}
    })

    assert_redirect(editor, ~p"/vendor-bills/#{ap.first}")
    [credit] = Procurement.list_canonical_vendor_credits!(opts)
    assert credit.vendor_id == ap.vendor_id
    assert credit.currency == "USD"
    assert Decimal.equal?(credit.total_amount, 15)
    assert [line] = Document.get_latest_document_version!(credit.id, opts).payload["lines"]
    assert line["account_id"] == ap.account_id
    assert_due(ap.first, opts, "35.00")
    assert_due(ap.second, opts, "50.00")
  end

  test "a recovered command cannot be reused for a different bill", %{conn: conn, ap: ap} do
    {:ok, _, html} = live(conn, ~p"/vendor-credits/new?from_bill=#{ap.first}")

    [token] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(input[name="_vendor_credit_form_command"]))
      |> LazyHTML.attribute("value")

    {:ok, editor, _} = live(conn, ~p"/vendor-credits/new?from_bill=#{ap.second}")

    render_hook(editor, "recover", %{
      "_vendor_credit_form_command" => token,
      "vendor_credit" => %{"amount" => "10.00"}
    })

    assert has_element?(
             editor,
             "#flash-error",
             "Vendor credit form session could not be recovered"
           )

    refute has_element?(editor, ~s(input[name="vendor_credit[amount]"][value="10.00"]))
  end

  defp submit_credit(editor, amount) do
    editor |> form("#vendor-credit-form", vendor_credit: %{amount: amount}) |> render_submit()
  end

  defp assert_due(id, opts, amount) do
    bill = Procurement.get_canonical_vendor_bill!(id, opts)
    assert Decimal.equal?(bill.amount_remaining, amount)
  end
end
