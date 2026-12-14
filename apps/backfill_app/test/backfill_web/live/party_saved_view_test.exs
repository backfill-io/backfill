# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.PartySavedViewTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import BackfillWeb.ReconciliationFixtures, only: [gl_account!: 2]
  import Phoenix.LiveViewTest

  alias Backfill.Connectors.Csv.Parser
  alias Backfill.Domains.{Finance, Ledger, Platform}
  alias Backfill.Resources.Finance.BankTransfer
  alias Backfill.SavedViews.DatasetExecutor
  alias BackfillWeb.ExportPath

  setup [:register_and_log_in_user]

  for path <- ["/expenses", "/vendor-bills", "/vendors", "/items"] do
    test "changing a dropdown preserves omitted search and date filters on #{path}", %{conn: conn} do
      path = unquote(path)
      search_key = if path == "/items", do: "q", else: "search"
      filters = %{search_key => "north"}

      filters =
        if path in ["/expenses", "/vendor-bills"],
          do: Map.merge(filters, %{"from" => "2026-04-01", "to" => "2026-04-30"}),
          else: filters

      {:ok, view, _} = live(conn, path <> "?" <> URI.encode_query(filters))
      change = if path == "/items", do: %{"active" => "true"}, else: %{"source" => "api"}
      render_change(view, "filter_change", change)
      query = view |> assert_patch() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      expected = Map.merge(filters, change)
      assert Map.take(query, Map.keys(expected)) == expected
    end
  end

  for {scope, path, party, column} <- [
        {:quotes, "/quotes", :customer_id, "document_number"},
        {:credit_memos, "/credit-memos", :customer_id, "document_number"},
        {:sales_receipts, "/sales-receipts", :customer_id, "document_number"},
        {:purchase_orders, "/purchase-orders", :vendor_id, "document_number"},
        {:vendor_credits, "/vendor-credits", :vendor_id, "document_number"},
        {:vendor_bills, "/vendor-bills", :vendor_id, "document_number"},
        {:expenses, "/expenses", :vendor_id, "merchant"},
        {:bill_payments, "/bill-payments", :vendor_id, "payment_id"}
      ] do
    test "#{scope} retain #{party} alongside the source on reload and export", %{
      conn: conn,
      tenant: tenant
    } do
      scope = unquote(scope)
      path = unquote(path)
      party = unquote(party)
      column = unquote(column)
      selected = party_id(tenant, party, "Selected")
      other = party_id(tenant, party, "Other")
      included = document(scope, tenant, {party, selected}, "MATCH")
      different_party = document(scope, tenant, {party, other}, "OTHER")

      different_source =
        document(scope, tenant, {party, selected}, "MANUAL", %{source_system: "manual"})

      params = %{Atom.to_string(party) => selected, "source" => "api"}

      {:ok, view, _} = live(conn, path <> "?" <> URI.encode_query(params))
      assert has_element?(view, row(included))
      refute has_element?(view, row(different_party))
      saved = save_view(view, scope, conn.assigns.actor)
      assert saved.filters == params

      {:ok, reloaded, _} = live(conn, path)
      assert has_element?(reloaded, row(different_party))
      assert has_element?(reloaded, row(different_source))

      reloaded
      |> element("button[phx-click=load_saved_view][phx-value-id='#{saved.id}']")
      |> render_click()

      query = reloaded |> assert_patch() |> URI.parse() |> Map.fetch!(:query)
      assert URI.decode_query(query) == params
      assert has_element?(reloaded, row(included))
      refute has_element?(reloaded, row(different_party))
      refute has_element?(reloaded, row(different_source))

      assert {:ok, %{rows: [result], total_count: 1}} = DatasetExecutor.execute(saved, tenant.id)
      assert result[column] == "MATCH"
      {headers, [values]} = DatasetExecutor.to_csv(scope, [result]) |> Parser.preview()
      assert Map.new(Enum.zip(headers, values))[column] == "MATCH"
    end
  end

  test "transfer search includes the memo, transfer number and source ID", %{
    conn: conn,
    tenant: tenant
  } do
    from = gl_account!(tenant, %{name: "Checking"})
    to = gl_account!(tenant, %{name: "Savings"})

    [memo, number, source, other] =
      for {id, number, memo} <- [
            {"T1", "1", "North branch"},
            {"T2", "NORTH-2", nil},
            {"NORTH-3", "3", nil},
            {"T4", "4", "South branch"}
          ] do
        Ash.create!(
          BankTransfer,
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: id,
            transfer_number: number,
            memo: memo,
            from_account_id: from.id,
            to_account_id: to.id,
            amount: Decimal.new("25.00"),
            currency: "USD",
            transfer_date: ~D[2026-04-01]
          },
          action: :ingest,
          tenant: tenant.id
        )
      end

    assert_selection(conn, :transfers, %{"q" => "north"}, "transfer_id", %{
      memo.id => "T1",
      number.id => "T2",
      source.id => "NORTH-3"
    })

    {:ok, view, _} = live(conn, ~p"/transfers?search=north&q=&from_account_id=#{from.id}")
    assert has_element?(view, row(memo))
    assert has_element?(view, "input[name=search][value=north]")
    assert has_element?(view, "select[name=from_acct] option[value='#{from.id}'][selected]")
    refute has_element?(view, row(other))

    for filters <- [%{"from_account_id" => false}, %{"to_acct" => "invalid"}] do
      view = %{scope: :transfers, filters: filters}
      assert {:ok, %{rows: [], total_count: 0}} = DatasetExecutor.execute(view, tenant.id)
    end
  end

  test "bill payments can be found by a vendor source reference", %{conn: conn, tenant: tenant} do
    payment = document(:bill_payments, tenant, {:vendor_id, "North-001"}, "BP1")
    document(:bill_payments, tenant, {:vendor_id, "South-002"}, "BP2")

    assert_selection(conn, :bill_payments, %{"q" => "north"}, "payment_id", %{
      payment.id => "BP1"
    })

    {:ok, view, _} = live(conn, ~p"/bill-payments?vendor_id=South-002")
    refute has_element?(view, row(payment))
    view |> element("button[phx-click=clear_filters]") |> render_click()
    assert has_element?(view, row(payment))
  end

  test "expenses retain category, vendor and import job together", %{conn: conn, tenant: tenant} do
    vendor = party_id(tenant, :vendor_id, "Selected")
    other = party_id(tenant, :vendor_id, "Other")
    job = Ecto.UUID.generate()

    [included | _] =
      for {number, id, category, import_id} <- [
            {"MATCH", vendor, "travel", job},
            {"OTHER-CATEGORY", vendor, "office", job},
            {"OTHER-VENDOR", other, "travel", job},
            {"OTHER-JOB", vendor, "travel", Ecto.UUID.generate()}
          ] do
        document(:expenses, tenant, {:vendor_id, id}, number, %{
          category: category,
          metadata: %{"import_job_id" => import_id}
        })
      end

    params = %{"category" => "travel", "vendor_id" => vendor, "import_job_id" => job}
    assert_selection(conn, :expenses, params, "merchant", %{included.id => "MATCH"})
  end

  test "expense search includes source ID, merchant, description and category", %{
    conn: conn,
    tenant: tenant
  } do
    vendor = {:vendor_id, party_id(tenant, :vendor_id, "Selected")}

    matches =
      for {merchant, attrs} <- [
            {"A", %{source_id: "NORTH-1"}},
            {"North Market", %{source_id: "expense-2"}},
            {"B", %{description: "North branch"}},
            {"C", %{category: "north"}}
          ],
          into: %{} do
        expense = document(:expenses, tenant, vendor, merchant, attrs)
        {expense.id, merchant}
      end

    document(:expenses, tenant, vendor, "South")
    assert_selection(conn, :expenses, %{"search" => "north"}, "merchant", matches)
  end

  test "bill search includes document number, source ID and vendor reference", %{
    conn: conn,
    tenant: tenant
  } do
    vendor = {:vendor_id, "supplier"}
    number = document(:vendor_bills, tenant, vendor, "NORTH-1", %{source_id: "bill-1"})
    source = document(:vendor_bills, tenant, vendor, "B2", %{source_id: "NORTH-2"})
    party = document(:vendor_bills, tenant, {:vendor_id, "north-co"}, "B3")
    document(:vendor_bills, tenant, vendor, "B4")

    assert_selection(conn, :vendor_bills, %{"search" => "north"}, "document_number", %{
      number.id => "NORTH-1",
      source.id => "B2",
      party.id => "B3"
    })
  end

  for {scope, party} <- [credit_memos: :customer_id, vendor_credits: :vendor_id],
      status <- ["open", "draft"] do
    test "#{scope} select displayed #{status} credits from the requested import", %{
      conn: conn,
      tenant: tenant
    } do
      scope = unquote(scope)
      party = unquote(party)
      selected = {party, party_id(tenant, party, "Selected")}
      job = Ecto.UUID.generate()

      records =
        for state <- ["open", "draft"], into: %{} do
          attrs = %{metadata: %{"import_job_id" => job}, status: state}
          {state, document(scope, tenant, selected, "C-#{state}", attrs)}
        end

      status = unquote(status)

      document(scope, tenant, selected, "OTHER-JOB", %{
        status: status,
        metadata: %{"import_job_id" => Ecto.UUID.generate()}
      })

      params = %{"status" => status, "import_job_id" => job}

      assert_selection(conn, scope, params, "document_number", %{
        records[status].id => "C-#{status}"
      })
    end
  end

  test "vendor credit search matches the stored vendor name", %{conn: conn, tenant: tenant} do
    vendor = {:vendor_id, party_id(tenant, :vendor_id, "Selected")}
    included = document(:vendor_credits, tenant, vendor, "A", %{vendor_name: "North Market"})
    document(:vendor_credits, tenant, vendor, "B", %{vendor_name: "South Market"})

    assert_selection(conn, :vendor_credits, %{"q" => "north"}, "document_number", %{
      included.id => "A"
    })
  end

  for {scope, party, search} <- [
        {:customers, :customer_id, "q"},
        {:vendors, :vendor_id, "search"}
      ] do
    test "#{scope} match source ID within an import", %{conn: conn, tenant: tenant} do
      party = unquote(party)
      job = Ecto.UUID.generate()
      included = party_id(tenant, party, "A", "NORTH-1", job)
      party_id(tenant, party, "B", "SOUTH-2", job)
      party_id(tenant, party, "C", "NORTH-3", Ecto.UUID.generate())
      params = %{unquote(search) => "north", "import_job_id" => job}
      assert_selection(conn, unquote(scope), params, "id", %{included => included})
    end
  end

  for {status, approval} <- [{"closed", :approved}, {"pending", :pending_approval}] do
    test "sales receipt search combines with the legacy #{status} status", %{
      conn: conn,
      tenant: tenant
    } do
      customer = {:customer_id, party_id(tenant, :customer_id, "Selected")}
      attrs = %{approval_status: unquote(approval)}
      match = document(:sales_receipts, tenant, customer, "NORTH-A", attrs)
      document(:sales_receipts, tenant, customer, "SOUTH-A", attrs)
      document(:sales_receipts, tenant, customer, "NORTH-B", %{approval_status: :draft})

      filters = %{"status" => unquote(status), "q" => "north"}

      assert_selection(conn, :sales_receipts, filters, "document_number", %{match.id => "NORTH-A"})
    end
  end

  test "the legacy product filter selects goods", %{conn: conn, tenant: tenant} do
    [product, _service, inactive] =
      for {id, type, active} <- [
            {"good", "good", true},
            {"service", "service", true},
            {"old", "good", false}
          ] do
        Finance.create_canonical_item!(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "api",
              "source_id" => id,
              "name" => id,
              "active" => active,
              "type" => type
            }
          },
          tenant: tenant.id
        )
      end

    assert_selection(conn, :items, %{"type" => "product", "active" => "true"}, "product_id", %{
      product.id => "good"
    })

    {:ok, view, _} = live(conn, ~p"/items?active=false")
    refute has_element?(view, row(product))
    assert has_element?(view, row(inactive))
  end

  test "a malformed party or import job ID cannot widen a saved selection", %{tenant: tenant} do
    customer = party_id(tenant, :customer_id, "Account")
    document(:quotes, tenant, {:customer_id, customer}, "QUOTE")

    for filters <- [
          %{"customer_filter" => "invalid"},
          %{"customer_id" => false},
          %{"customer_id" => customer, "import_job_id" => false}
        ] do
      view = %{scope: :quotes, filters: filters}
      assert {:ok, %{rows: [], total_count: 0}} = DatasetExecutor.execute(view, tenant.id)
    end
  end

  test "text vendor references keep their exact source IDs", %{tenant: tenant} do
    document(:vendor_bills, tenant, {:vendor_id, "supplier-1"}, "ONE")
    document(:vendor_bills, tenant, {:vendor_id, "supplier-10"}, "TEN")
    view = %{scope: :vendor_bills, filters: %{"vendor_filter" => "supplier-1"}}

    assert {:ok, %{rows: [%{"document_number" => "ONE"}], total_count: 1}} =
             DatasetExecutor.execute(view, tenant.id)

    invalid = %{view | filters: %{"vendor_filter" => false}}
    assert {:ok, %{rows: [], total_count: 0}} = DatasetExecutor.execute(invalid, tenant.id)
  end

  defp row(record), do: "tr[phx-value-id='#{record.id}']"

  defp assert_selection(conn, scope, params, column, matches) do
    path = "/" <> String.replace(Atom.to_string(scope), "_", "-")
    {:ok, view, html} = live(conn, path <> "?" <> URI.encode_query(params))

    ids =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("tr[phx-value-id]")
      |> LazyHTML.attribute("phx-value-id")

    assert Enum.sort(ids) == Enum.sort(Map.keys(matches))
    actor = conn.assigns.actor
    saved = save_view(view, scope, actor)
    assert saved.filters == params
    values = Enum.sort(Map.values(matches))
    count = length(values)

    assert {:ok, %{rows: rows, total_count: ^count}} =
             DatasetExecutor.execute(saved, saved.tenant_id)

    assert Enum.sort(Enum.map(rows, &Map.fetch!(&1, column))) == values

    assert {:ok, _, file, ^count} = DatasetExecutor.export(saved, actor, "dataset")
    path = Path.join([ExportPath.base_dir(), saved.tenant_id, file])
    on_exit(fn -> File.rm(path) end)
    exported = for {_, row} <- Parser.stream_rows(path), do: Map.fetch!(row, column)
    assert Enum.sort(exported) == values
  end

  defp save_view(view, scope, actor) do
    view |> element("button[phx-click=open_save_view_modal]") |> render_click()

    view
    |> form("form[phx-submit=save_current_view]", %{"name" => "Selected party"})
    |> render_submit()

    [saved] = Platform.list_saved_views_for_scope!(scope, tenant: actor.tenant.id, actor: actor)
    saved
  end

  defp party_id(tenant, party, name), do: party_id(tenant, party, name, name, nil)

  defp party_id(tenant, :customer_id, name, source_id, job) do
    Finance.create_canonical_customer!(
      %{
        tenant_id: tenant.id,
        canonical: %{
          "source_system" => "api",
          "source_id" => source_id,
          "name" => name,
          "metadata" => %{"import_job_id" => job}
        }
      },
      tenant: tenant.id
    ).id
  end

  defp party_id(tenant, :vendor_id, name, source_id, job) do
    Ledger.create_canonical_vendor!(
      %{
        tenant_id: tenant.id,
        source_system: "api",
        source_id: source_id,
        name: name,
        metadata: %{"import_job_id" => job}
      },
      tenant: tenant.id
    ).id
  end

  defp document(scope, tenant, {key, id}, number, overrides \\ %{}) do
    base = %{
      key => id,
      tenant_id: tenant.id,
      source_id: number,
      source_system: "api",
      currency: "USD"
    }

    base = Map.merge(base, overrides)
    attrs = Map.merge(base, %{document_number: number, total_amount: Decimal.new("12.50")})
    issued = ~U[2026-04-01 12:00:00Z]
    date = DateTime.to_date(issued)
    opts = [tenant: tenant.id]

    case scope do
      :quotes ->
        ingest_quote!(Map.put(attrs, :issued_at, issued), opts)

      :credit_memos ->
        create_canonical_credit_memo!(Map.put(attrs, :issued_at, issued), opts)

      :sales_receipts ->
        ingest_sales_receipt!(
          Map.merge(attrs, %{receipt_date: date, amount: attrs.total_amount}),
          opts
        )

      :purchase_orders ->
        ingest_purchase_order!(Map.put(attrs, :issued_at, issued), opts)

      :vendor_credits ->
        ingest_vendor_credit!(Map.put(attrs, :credit_date, date), opts)

      :vendor_bills ->
        create_canonical_vendor_bill!(Map.put(attrs, :bill_date, date), opts)

      :expenses ->
        create_expense!(
          Map.merge(base, %{expense_date: date, amount: attrs.total_amount, vendor_name: number}),
          opts
        )

      :bill_payments ->
        create_canonical_bill_payment!(
          Map.merge(base, %{payment_date: date, amount: attrs.total_amount}),
          opts
        )
    end
  end
end
