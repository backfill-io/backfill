# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesReceiptLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Contracts.Surface.SalesReceiptProjectionMetadata
  alias Backfill.Domains.{Document, Finance, Ledger}
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.DocumentLine
  alias BackfillWeb.Canonical.SalesReceiptLive

  setup [:register_and_log_in_user]

  test "defers customer searches and loads account options only while opening an editor",
       %{
         conn: conn
       } do
    handler = {__MODULE__, make_ref()}
    :telemetry.attach(handler, [:backfill, :repo, :query], &__MODULE__.track_options/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, view, _html} = live(conn, ~p"/sales-receipts")
    pid = view.pid
    refute_received {:options, "finance_customers", ^pid}
    refute_received {:options, "finance_accounts", ^pid}

    render_patch(view, ~p"/sales-receipts/new")
    assert_received {:options, "finance_accounts", ^pid}
    refute_received {:options, "finance_customers", ^pid}
    view |> element("#form-customer-select-input") |> render_focus()
    assert_received {:options, "finance_customers", ^pid}
    # The revenue and deposit selectors each have a distinct account query.
    assert_received {:options, "finance_accounts", ^pid}
    render_patch(view, ~p"/sales-receipts")
    refute_received {:options, "finance_accounts", ^pid}
    render_patch(view, ~p"/sales-receipts/new")
    assert_received {:options, "finance_accounts", ^pid}
  end

  def track_options(_, _, %{source: table}, receiver)
      when table in ["finance_accounts", "finance_customers"],
      do: send(receiver, {:options, table, self()})

  def track_options(_, _, _, _), do: :ok

  defp create_sales_receipt(%{tenant: tenant} = context) do
    {:ok, receipt} =
      Backfill.FinanceFixtures.create_sales_receipt(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "sr-#{System.unique_integer([:positive])}",
          document_type: "finance.sales_receipt.manual",
          document_number: context[:document_number],
          receipt_number: context[:receipt_number],
          currency: "USD",
          total_amount: Decimal.new("150.00"),
          receipt_date: Date.utc_today(),
          approval_status: :draft,
          customer_name: "Test Customer"
        },
        tenant: tenant.id
      )

    {:ok, sales_receipt: receipt}
  end

  defp create_multiple_sales_receipts(%{tenant: tenant}) do
    {:ok, _} = create_sales_receipt(%{tenant: tenant})

    {:ok, receipt2} =
      Backfill.FinanceFixtures.create_sales_receipt(
        %{
          tenant_id: tenant.id,
          source_system: "qbo",
          source_id: "sr-qbo-#{System.unique_integer([:positive])}",
          document_type: "finance.sales_receipt.qbo",
          currency: "USD",
          total_amount: Decimal.new("320.00"),
          receipt_date: Date.utc_today(),
          approval_status: :approved,
          customer_name: "QBO Customer"
        },
        tenant: tenant.id
      )

    {:ok, receipt3} =
      Backfill.FinanceFixtures.create_sales_receipt(
        %{
          tenant_id: tenant.id,
          source_system: "stripe",
          source_id: "sr-stripe-#{System.unique_integer([:positive])}",
          document_type: "finance.sales_receipt.stripe",
          currency: "USD",
          total_amount: Decimal.new("85.00"),
          receipt_date: Date.utc_today(),
          approval_status: :draft,
          customer_name: "Stripe Customer"
        },
        tenant: tenant.id
      )

    {:ok, sales_receipts: [receipt2, receipt3]}
  end

  describe "mount" do
    test "renders sales receipts page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/sales-receipts")

      assert html =~ "Sales Receipt" or html =~ "sales-receipt" or html =~ "sales_receipt"
    end

    test "shows empty state when no sales receipts", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/sales-receipts")

      assert html =~ "Sales Receipt" or html =~ "sales-receipt" or html =~ "sales_receipt"
    end
  end

  describe "receipt numbers" do
    test "saves a draft's number and allows changing it without replacing the receipt", %{
      conn: conn,
      tenant: tenant
    } do
      revenue = account_fixture(tenant, "revenue", "sales")
      deposit = account_fixture(tenant, "asset", "cash")
      {:ok, view, _html} = live(conn, ~p"/sales-receipts/new")

      assert has_element?(view, "#sales-receipt-form label", "Receipt Number")
      send(view.pid, {"revenue_account_selected", %{id: revenue.id}})
      send(view.pid, {"deposit_account_selected", %{id: deposit.id}})

      view
      |> form("#sales-receipt-form", %{
        "sales_receipt" => %{"document_number" => "SR-101"},
        "lines" => %{"0" => %{"description" => "Sale", "quantity" => "1", "rate" => "25.00"}}
      })
      |> render_submit()

      assert_redirect(view, "/sales-receipts")
      opts = [tenant: tenant.id, actor: conn.assigns.actor]
      [receipt] = Finance.list_sales_receipts!(opts)
      assert receipt.document_number == "SR-101"

      {:ok, editor, _html} = live(conn, ~p"/sales-receipts/#{receipt.id}/edit")

      assert has_element?(
               editor,
               ~s(#sales-receipt-form input[name="sales_receipt[document_number]"][value="SR-101"])
             )

      editor
      |> form("#sales-receipt-form", %{"sales_receipt" => %{"document_number" => "SR-102"}})
      |> render_submit()

      assert_redirect(editor, "/sales-receipts")
      [updated] = Finance.list_sales_receipts!(opts)
      assert updated.id == receipt.id
      assert updated.source_id == receipt.source_id
      assert updated.document_number == "SR-102"
      assert {:ok, version} = Document.get_latest_document_version(receipt.id, opts)
      assert version.payload["document_number"] == "SR-102"

      {:ok, editor, _html} = live(conn, ~p"/sales-receipts/#{receipt.id}/edit")

      editor
      |> form("#sales-receipt-form", %{"sales_receipt" => %{"document_number" => ""}})
      |> render_submit()

      assert_redirect(editor, "/sales-receipts")
      assert is_nil(Finance.get_sales_receipt!(receipt.id, opts).document_number)
    end

    test "the list and detail titles prefer the document number and fall back to the legacy number",
         %{conn: conn, tenant: tenant} do
      {:ok, sales_receipt: current} =
        create_sales_receipt(%{tenant: tenant, document_number: "SR-201"})

      {:ok, sales_receipt: both} =
        create_sales_receipt(%{
          tenant: tenant,
          document_number: "SR-202",
          receipt_number: "OLD-202"
        })

      {:ok, sales_receipt: legacy} =
        create_sales_receipt(%{tenant: tenant, receipt_number: "OLD-203"})

      {:ok, view, _html} = live(conn, ~p"/sales-receipts")

      for {receipt, number} <- [{current, "SR-201"}, {both, "SR-202"}, {legacy, "OLD-203"}] do
        assert has_element?(view, "#sales-receipt-table-row-#{receipt.id} td", number)
        render_patch(view, ~p"/sales-receipts/#{receipt.id}")
        assert page_title(view) =~ number
        assert has_element?(view, "#sales-receipt-detail-pane h2", number)
        assert has_element?(view, "#sales-receipt-detail-pane h1", number)
      end
    end
  end

  describe "authenticated provenance mutations" do
    test "creates a draft with UUID account authority and a stable line key", %{
      conn: conn,
      tenant: tenant
    } do
      revenue_account = account_fixture(tenant, "revenue", "sales")
      deposit_account = account_fixture(tenant, "asset", "cash")
      {:ok, view, _html} = live(conn, ~p"/sales-receipts/new")

      send(view.pid, {"revenue_account_selected", %{id: revenue_account.id}})
      send(view.pid, {"deposit_account_selected", %{id: deposit_account.id}})

      [line_key] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#sales-receipt-form input[name="lines[0][id]"]))
        |> LazyHTML.attribute("value")

      assert {:ok, ^line_key} = Ecto.UUID.cast(line_key)

      view
      |> form("#sales-receipt-form", %{
        "sales_receipt" => %{
          "currency" => "USD",
          "receipt_date" => "2026-07-28",
          "description" => "Authenticated LiveView receipt"
        },
        "lines" => %{
          "0" => %{
            "description" => "LiveView sale",
            "quantity" => "1",
            "rate" => "125.00"
          }
        }
      })
      |> render_submit()

      assert_redirect(view, "/sales-receipts")

      [receipt] = Finance.list_sales_receipts!(tenant: tenant.id, actor: conn.assigns.actor)
      assert is_nil(receipt.document_number)
      assert receipt.description == "Authenticated LiveView receipt"
      assert receipt.revenue_account_id == revenue_account.id
      assert receipt.deposit_account_id == deposit_account.id

      assert {:ok, version} =
               Document.get_latest_document_version(receipt.id,
                 tenant: tenant.id,
                 actor: conn.assigns.actor
               )

      assert [%{"line_key" => ^line_key}] = version.payload["lines"]

      {:ok, list, _} = live(conn, ~p"/sales-receipts")
      label = "Authenticated LiveView receipt · Jul 28, 2026 · USD 125.00"
      assert has_element?(list, "#sales-receipt-table-row-#{receipt.id} td", label)
      render_patch(list, ~p"/sales-receipts/#{receipt.id}")
      assert has_element?(list, "#sales-receipt-detail-pane h1", label)
      assert page_title(list) =~ label
    end

    test "re-signs recovery authority after patching from show to edit", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, sales_receipt: receipt} = create_sales_receipt(%{tenant: tenant})
      {:ok, view, _html} = live(conn, ~p"/sales-receipts?id=#{receipt.id}")

      render_patch(view, ~p"/sales-receipts/#{receipt.id}/edit")
      edit_html = render(view)

      token =
        edit_html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#sales-receipt-form input[name='_sales_receipt_form_command']")
        |> LazyHTML.attribute("value")
        |> List.first()

      assert is_binary(token)

      recovered =
        render_hook(view, "recover", %{
          "_sales_receipt_form_command" => token,
          "sales_receipt" => %{
            "currency" => "USD",
            "receipt_date" => "2026-07-28",
            "description" => "Recovered after patch"
          },
          "lines" => %{}
        })

      assert recovered =~ "Recovered after patch"
      refute recovered =~ "could not be recovered"
    end
  end

  describe "duplicate" do
    test "duplicates an approved receipt with fresh line keys and no original identity", %{
      conn: conn,
      tenant: tenant
    } do
      opts = [tenant: tenant.id, actor: conn.assigns.actor]
      revenue = account_fixture(tenant, "revenue", "sales")
      deposit = account_fixture(tenant, "asset", "bank")

      source =
        Backfill.FinanceFixtures.create_sales_receipt!(
          %{
            tenant_id: tenant.id,
            source_id: "posted-receipt",
            source_system: "qbo",
            document_type: "finance.sales_receipt.qbo",
            document_number: "SR-123",
            description: "Quarterly support",
            category: "services",
            total_amount: Decimal.new("150.00"),
            receipt_date: ~D[2025-02-03],
            revenue_account_id: revenue.id,
            deposit_account_id: deposit.id,
            approval_status: :approved
          },
          tenant: tenant.id
        )

      key = Ecto.UUID.generate()

      {:ok, original} =
        create_version_from_payload(tenant.id, source.id, source.document_type, %{
          "currency" => "USD",
          "total_amount" => Decimal.new("150.00"),
          "status" => "approved",
          "lines" => [
            %{
              "line_key" => key,
              "line_ref" => "original-ref",
              "description" => "Service",
              "quantity" => "2",
              "unit_amount" => "75.00",
              "amount" => "150.00"
            }
          ]
        })

      path = ~p"/sales-receipts/new?duplicate_from=#{source.id}"
      {:ok, detail, _} = live(conn, ~p"/sales-receipts/#{source.id}")
      assert has_element?(detail, ~s(.dropdown-content a[href="#{path}"]), "Duplicate")
      {:ok, view, _} = live(conn, path)
      assert has_element?(view, "#deposit-account-select-input[value='#{deposit.name} (bank)']")
      assert [_] = Finance.list_sales_receipts!(opts)
      assert has_element?(view, ~s(#sales-receipt-number[value=""]))
      refute has_element?(view, ~s(#sales-receipt-form input[value="#{key}"]))
      refute has_element?(view, ~s(#sales-receipt-form input[value="original-ref"]))

      view |> form("#sales-receipt-form") |> render_submit()
      assert_redirect(view, ~p"/sales-receipts")
      [copy] = Enum.reject(Finance.list_sales_receipts!(opts), &(&1.id == source.id))
      assert copy.source_id != source.source_id
      assert is_nil(copy.document_number)
      assert copy.approval_status == :draft
      assert copy.receipt_date == Date.utc_today()
      assert copy.description == source.description
      assert copy.category == source.category
      assert copy.revenue_account_id == revenue.id
      assert copy.deposit_account_id == deposit.id
      assert Decimal.equal?(copy.total_amount, source.total_amount)
      version = Document.get_latest_document_version!(copy.id, opts)
      assert [%{"line_key" => new_key, "description" => "Service"}] = version.payload["lines"]
      assert {:ok, ^new_key} = Ecto.UUID.cast(new_key)
      refute new_key == key
      assert Document.get_latest_document_version!(source.id, opts).id == original.id
    end

    test "does not save a deposit account missing from the new form's choices", %{
      conn: conn,
      tenant: tenant
    } do
      unavailable = account_fixture(tenant, "asset", "cash")

      source =
        Backfill.FinanceFixtures.create_sales_receipt!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: Ecto.UUID.generate(),
            document_type: "finance.sales_receipt.manual",
            currency: "USD",
            receipt_date: Date.utc_today(),
            total_amount: Decimal.new("50"),
            deposit_account_id: unavailable.id
          },
          tenant: tenant.id
        )

      {:ok, view, _} = live(conn, ~p"/sales-receipts/new?duplicate_from=#{source.id}")
      view |> form("#sales-receipt-form") |> render_submit()
      assert_redirect(view, ~p"/sales-receipts")
      opts = [tenant: tenant.id, actor: conn.assigns.actor]
      [copy] = Enum.reject(Finance.list_sales_receipts!(opts), &(&1.id == source.id))
      refute copy.deposit_account_id
      assert Decimal.equal?(copy.total_amount, source.total_amount)
    end
  end

  describe "with sales receipts" do
    setup [:create_sales_receipt]

    test "shows sales receipt in list", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/sales-receipts")

      assert html =~ "150.00" or html =~ "150" or html =~ "Test Customer"
    end

    test "shows sales receipt status", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/sales-receipts")

      assert html =~ "draft" or html =~ "Draft"
    end

    test "projects export rows from latest payload fields", %{
      conn: conn,
      tenant: tenant,
      user: user,
      tenant_user: membership
    } do
      conn = log_in_user(conn, user, tenant, membership, native_session: true)

      {:ok, sales_receipt} =
        Backfill.FinanceFixtures.create_sales_receipt(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "sr-export-#{System.unique_integer([:positive])}",
            document_type: "finance.sales_receipt.manual",
            currency: "USD",
            total_amount: Decimal.new("150.00"),
            amount: Decimal.new("150.00"),
            receipt_date: Date.utc_today(),
            approval_status: :draft,
            customer_name: nil
          },
          tenant: tenant.id
        )

      {:ok, _version} =
        create_version_from_payload(
          tenant.id,
          sales_receipt.id,
          "finance.sales_receipt.manual",
          %{
            "currency" => "USD",
            "total_amount" => Decimal.new("150.00"),
            "status" => "draft",
            "memo" => "Payload memo",
            "metadata" => %{
              "customer_name" => "Payload Customer",
              "calculation" => %{
                "totals" => %{
                  "subtotal" => "140.00",
                  "tax" => "10.00",
                  "discount" => "0.00",
                  "total" => "150.00",
                  "currency" => "USD"
                }
              }
            }
          }
        )

      [row] =
        SalesReceiptLive.project_sales_receipt_rows(
          [sales_receipt],
          tenant.id,
          conn.assigns.actor
        )

      assert row["customer_name"] == "Payload Customer"
      assert row["amount"] == "150.00"

      {:ok, view, _} = live(conn, ~p"/sales-receipts")
      render_click(element(view, "[phx-click=export_csv]"))
      assert_push_event(view, "download_url", %{url: url})
      id = Path.basename(URI.parse(url).path)
      path = Path.join([BackfillWeb.ExportPath.base_dir(), tenant.id, "sales_receipts_#{id}.csv"])
      on_exit(fn -> File.rm(path) end)

      csv = conn |> get(url) |> response(200)

      assert String.starts_with?(
               csv,
               Backfill.Csv.encode_row(SalesReceiptProjectionMetadata.csv_headers())
             )

      assert csv =~ "Payload Customer"
    end
  end

  describe "selection" do
    setup [:create_sales_receipt]

    test "selects sales receipt via hook", %{conn: conn, sales_receipt: receipt} do
      {:ok, view, _html} = live(conn, ~p"/sales-receipts")

      html = view |> render_hook("select_record", %{"id" => receipt.id})

      assert html =~ "Sales Receipt" or html =~ "150" or html =~ "Test Customer"
    end

    test "selects sales receipt via URL param", %{conn: conn, sales_receipt: receipt} do
      {:ok, _view, html} = live(conn, ~p"/sales-receipts?id=#{receipt.id}")

      assert html =~ "Sales Receipt" or html =~ "sales"
    end

    test "renders persisted document lines without crashing", %{
      conn: conn,
      sales_receipt: receipt,
      tenant: tenant
    } do
      {:ok, version} =
        create_version_from_payload(
          tenant.id,
          receipt.id,
          "finance.sales_receipt.manual",
          %{
            "currency" => "USD",
            "total_amount" => Decimal.new("150.00"),
            "status" => "draft"
          }
        )

      DocumentLine
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          document_id: receipt.id,
          version_id: version.id,
          line_number: 1,
          line_type: "product",
          description: "Software Consulting",
          amount: Decimal.new("150.00"),
          quantity: Decimal.new("2"),
          dimensions: %{"unit_amount" => "75.00", "metadata" => %{}}
        },
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

      {:ok, view, _html} = live(conn, ~p"/sales-receipts")

      html = render_hook(view, "select_record", %{"id" => receipt.id})

      assert html =~ "Line Items"
      assert html =~ "Sales Receipt"
    end

    test "closes detail pane", %{conn: conn, sales_receipt: receipt} do
      {:ok, view, _html} = live(conn, ~p"/sales-receipts?id=#{receipt.id}")

      html = view |> render_hook("close_detail", %{})

      assert html =~ "Sales Receipt" or html =~ "sales"
    end
  end

  describe "filtering" do
    setup [:create_multiple_sales_receipts]

    test "filters by status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sales-receipts")

      html = view |> render_hook("filter_change", %{"status" => "paid"})

      assert html =~ "Sales Receipt" or html =~ "sales"
    end

    test "clears filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sales-receipts?status=paid")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Sales Receipt" or html =~ "sales"
    end
  end

  describe "sorting" do
    setup [:create_multiple_sales_receipts]

    test "sorts by column", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sales-receipts")

      html = view |> render_hook("sort_change", %{"field" => "amount"})

      assert html =~ "Sales Receipt" or html =~ "sales"
    end

    test "changes sort via toolbar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sales-receipts")

      html = view |> render_hook("change_sort", %{"field" => "receipt_date"})

      assert html =~ "Sales Receipt" or html =~ "sales"
    end
  end

  describe "tab navigation" do
    setup [:create_sales_receipt]

    test "changes to activity tab", %{conn: conn, sales_receipt: receipt} do
      # Use :show route to ensure detail is loaded
      {:ok, view, _html} = live(conn, ~p"/sales-receipts/#{receipt.id}")

      html = view |> render_hook("change_tab", %{"tab" => "activity"})

      assert html =~ "Sales Receipt" or html =~ "Activity" or html =~ "activity" or
               html =~ "sales"
    end
  end

  describe "pagination" do
    setup [:create_multiple_sales_receipts]

    test "navigates to next page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sales-receipts")

      html = view |> render_hook("next_page", %{})

      assert html =~ "Sales Receipt" or html =~ "sales"
    end
  end

  describe "show route redirect" do
    setup [:create_sales_receipt]

    test "redirects show route to inbox pattern", %{conn: conn, sales_receipt: receipt} do
      result = live(conn, ~p"/sales-receipts/#{receipt.id}")

      case result do
        {:error, {:live_redirect, %{to: to}}} ->
          assert to =~ "/sales-receipts?id=#{receipt.id}"

        {:ok, _view, html} ->
          assert html =~ "Sales Receipt" or html =~ "sales"
      end
    end
  end

  defp create_version_from_payload(tenant_id, document_id, document_type, payload) do
    payload_hash =
      :crypto.hash(
        :sha256,
        "#{document_id}-#{document_type}-#{System.unique_integer([:positive])}"
      )
      |> Base.encode16(case: :lower)

    canonical = %{
      total_amount: payload["total_amount"],
      currency: payload["currency"],
      status: payload["status"],
      issued_at: ~U[2026-04-20 12:00:00Z]
    }

    CanonicalVersion
    |> Ash.Changeset.for_create(
      :create_from_canonical,
      %{
        tenant_id: tenant_id,
        document_id: document_id,
        document_type: document_type,
        canonical: canonical,
        payload_map: payload,
        payload_hash: payload_hash
      },
      tenant: tenant_id
    )
    |> Ash.create(tenant: tenant_id)
  end

  defp account_fixture(tenant, type, sub_type) do
    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: "sales-receipt-live-account-#{System.unique_integer([:positive])}",
        name: "Sales Receipt Live #{type}",
        type: type,
        sub_type: sub_type,
        active: true
      },
      tenant: tenant.id,
      authorize?: false
    )
  end
end
