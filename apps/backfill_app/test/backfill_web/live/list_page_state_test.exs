# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ListPageStateTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.FinanceFixtures
  alias Backfill.Inbound.Finance.QuoteWorkflow
  alias Backfill.TenantsFixtures

  setup [:register_and_log_in_user]

  test "grouping and browser navigation preserve rows with the detail pane open", ctx do
    customer = customer!(ctx.tenant)
    {:ok, view, _} = live(ctx.conn, "/customers/#{customer.id}")
    assert has_element?(view, "#customers-table-row-#{customer.id}")

    view
    |> element("button[phx-click='change_group'][phx-value-field='source_system']")
    |> render_click()

    assert has_element?(view, "#customer-show")
    assert has_element?(view, "#customers-table-row-#{customer.id}")
    assert has_element?(view, "#customers-table tr[phx-click='toggle_group']")

    render_patch(view, "/customers/#{customer.id}")
    assert has_element?(view, "#customers-table-row-#{customer.id}")
    refute has_element?(view, "#customers-table tr[phx-click='toggle_group']")
  end

  test "filters reload the list even when a detail pane is open", ctx do
    first = customer!(ctx.tenant, "First Customer")
    second = customer!(ctx.tenant, "Second Customer")
    {:ok, view, _} = live(ctx.conn, "/customers/#{first.id}")

    render_patch(view, "/customers/#{first.id}?q=Second")
    refute has_element?(view, "#customers-table-row-#{first.id}")
    assert has_element?(view, "#customers-table-row-#{second.id}")
    assert has_element?(view, "#customer-show")

    render_patch(view, "/customers/#{first.id}")
    assert has_element?(view, "#customers-table-row-#{first.id}")
    assert has_element?(view, "#customers-table-row-#{second.id}")
  end

  test "bulk selection is cleared on filtering and Clear resets the visible checkboxes", ctx do
    first = invoice!(ctx.tenant, "LIST-A")
    second = invoice!(ctx.tenant, "LIST-B")
    {:ok, view, _} = live(ctx.conn, "/invoices")
    render_click(view, "toggle_select", %{"id" => first.id})
    render_click(view, "filter_change", %{"search" => "LIST-B"})

    refute has_element?(view, "#invoices-table-row-#{first.id}")
    assert has_element?(view, "#invoices-table-row-#{second.id}")
    refute has_element?(view, "#invoices-table input[checked]")
    refute has_element?(view, "button[phx-click='bulk_action:void']")

    render_click(view, "select_all")
    assert has_element?(view, "#invoices-table-row-#{second.id} input[checked]")
    render_click(view, "bulk_action:void")
    assert has_element?(view, "button[phx-click='confirm_bulk_action']", "Void 1 record")
    assert Enum.map(assigns(view).selected_records_for_modal, & &1.id) == [second.id]

    render_click(view, "cancel_bulk_action")
    view |> element("button[phx-click='clear_selection']") |> render_click()
    refute has_element?(view, "#invoices-table input[checked]")
    refute has_element?(view, "button[phx-click='bulk_action:void']")
  end

  test "pagination clears old selections and keyboard navigation selects the new page", ctx do
    first = customer!(ctx.tenant, "A Customer")
    second = customer!(ctx.tenant, "B Customer")
    {:ok, view, _} = live(ctx.conn, "/customers")
    render_click(view, "change_per_page", %{"per_page" => "1"})
    render_click(view, "toggle_select", %{"id" => first.id})
    render_click(view, "next_page")

    assert has_element?(view, "#customers-table-row-#{second.id}")
    refute has_element?(view, "#customers-table input[checked]")
    assert assigns(view).selected_ids == MapSet.new()

    render_click(view, "list_keydown", %{"key" => "ArrowLeft"})
    assert has_element?(view, "#customers-table-row-#{first.id}[data-list-row-selected='true']")
    assert has_element?(view, "#customer-show")
    render_click(view, "list_keydown", %{"key" => "ArrowRight"})
    assert has_element?(view, "#customers-table-row-#{second.id}[data-list-row-selected='true']")
    assert assigns(view).selected_customer.id == second.id
  end

  test "removing the customer filter from the URL restores all invoices", ctx do
    customer = customer!(ctx.tenant)
    first = invoice!(ctx.tenant, "OWN-CUSTOMER", customer.id)
    second = invoice!(ctx.tenant, "OTHER-CUSTOMER")
    {:ok, view, _} = live(ctx.conn, "/invoices?customer_id=#{customer.id}")
    assert has_element?(view, "#invoices-table-row-#{first.id}")
    refute has_element?(view, "#invoices-table-row-#{second.id}")

    render_patch(view, "/invoices")
    assert has_element?(view, "#invoices-table-row-#{first.id}")
    assert has_element?(view, "#invoices-table-row-#{second.id}")
  end

  test "selecting a customer loads its detail once and sorting loads the list once", ctx do
    customer = customer!(ctx.tenant)
    {:ok, view, _} = live(ctx.conn, "/customers")
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:backfill, :repo, :query],
        &__MODULE__.capture_query/4,
        {self(), "finance_customers"}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    view |> element("#customers-table-row-#{customer.id}") |> render_click()
    assert has_element?(view, "#customer-show")
    assert length(list_queries()) == 1

    render_click(view, "close_detail")
    list_queries()
    render_click(view, "sort_change", %{"field" => "name"})
    # One page read plus one count; no duplicate event-handler read.
    assert length(list_queries()) == 2
  end

  for {path, prefix} <- [{"/quotes/new", "quote"}, {"/sales-receipts/new", "sales-receipt"}] do
    test "#{prefix} renders draft totals and updates rows through the shared grid", %{
      conn: conn
    } do
      prefix = unquote(prefix)
      {:ok, view, _html} = live(conn, unquote(path))
      assert has_element?(view, "##{prefix}-form ##{prefix}-form-totals-panel")
      grid = "##{prefix}-line-items-grid"
      view |> element("#{grid} [data-role=add-line]") |> render_click()
      assert has_element?(view, "#{grid} #li-row-1")
      view |> element("#{grid} [phx-click=remove_line][phx-value-index='0']") |> render_click()
      assert has_element?(view, "#{grid} #li-row-0")
      refute has_element?(view, "#{grid} #li-row-1")
    end
  end

  test "a large directory stays off the invoice page until searched, including on reconnect",
       ctx do
    seed_directory(ctx.tenant, 9_999)
    customer = customer!(ctx.tenant, "Sample Customer")
    recurring = customer!(ctx.tenant, "Recurring Customer")
    invoice = invoice!(ctx.tenant, "SMALL-PAGE", customer.id)

    for n <- 1..49, do: invoice!(ctx.tenant, "REPEAT-#{n}", recurring.id)

    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:backfill, :repo, :query],
        &__MODULE__.capture_directory/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    conn = get(ctx.conn, "/invoices")

    assert html_response(conn, 200)
           |> LazyHTML.from_fragment()
           |> LazyHTML.query_by_id("invoice-#{invoice.id}-customer")
           |> LazyHTML.text() =~ customer.name

    assert_received {:directory, 2, query}
    refute query =~ "metadata"
    refute_received {:directory, _, _}

    {:ok, view, _} = live(conn)
    assert has_element?(view, "#invoice-#{invoice.id}-customer", customer.name)
    assert length(assigns(view).invoices) == 50

    assert Enum.sort(assigns(view).customers) ==
             Enum.sort([
               %{id: customer.id, name: customer.name},
               %{id: recurring.id, name: recurring.name}
             ])

    assert_received {:directory, 2, _}
    refute_received {:directory, _, _}

    input = element(view, "#filter-customer-select-input")
    render_focus(input)
    assert_received {:directory, 50, query}
    assert query =~ "LIMIT"
    refute query =~ "metadata"
    refute has_element?(view, "#filter-customer-select-dropdown [phx-value-id='#{customer.id}']")

    render_hook(input, "search", %{"value" => "sAMpLe"})
    assert_received {:directory, 1, _}

    assert has_element?(
             view,
             "#filter-customer-select-input[aria-activedescendant=filter-customer-select-dropdown-option-0]"
           )

    render_hook(input, "keydown", %{"key" => "Enter"})

    assert has_element?(
             view,
             "#filter-customer-select-input[data-selected-label='Sample Customer']"
           )

    assert assigns(view).customer_filter == customer.id
    assert_received {:directory, 1, _}
    assert_received {:directory, 1, _}
    refute_received {:directory, _, _}

    render_patch(view, "/invoices?customer_id=#{customer.id}&q=no-matches")
    refute has_element?(view, "#invoice-#{invoice.id}-customer")
    assert has_element?(view, "#filter-customer-select-input[value='Sample Customer']")
    refute_received {:directory, _, _}
  end

  test "off-page invoice resolves its customer and defers ledger and history in both phases",
       ctx do
    customer = customer!(ctx.tenant, "Off-page customer")
    invoice = invoice!(ctx.tenant, "OFF-PAGE", customer.id)
    second = invoice!(ctx.tenant, "NEXT")

    for description <- ["Original", "Corrected"] do
      assert {:ok, _} =
               Versioning.create_version(invoice, "finance.invoice", ctx.tenant.id,
                 payload_map: %{
                   "total_amount" => "100.00",
                   "lines" => [
                     %{"description" => description, "amount" => "100.00", "item_id" => "legacy"}
                   ]
                 }
               )
    end

    handler = make_ref()

    :ok =
      :telemetry.attach(handler, [:backfill, :repo, :query], &__MODULE__.capture_detail/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)

    conn = get(ctx.conn, "/invoices/#{invoice.id}?q=no-matches")
    assert html_response(conn, 200) =~ "Corrected"
    assert_overview_reads()

    {:ok, view, _} = live(conn)
    assert assigns(view).customers == []
    assert assigns(view).invoice_customer.id == customer.id
    assert [%{"description" => "Corrected"}] = assigns(view).invoice_line_items
    assert_overview_reads()

    render_click(view, "change_tab", %{"tab" => "ledger"})
    assert_received {:details, "finance_journal_entries", 0}
    refute_received {:details, _, _}

    render_click(view, "change_tab", %{"tab" => "activity"})
    assert_received {:details, "canonical_versions", 2}
    assert_received {:details, "audit_logs", _}
    assert Enum.count(assigns(view).activity_timeline, &(&1.type == :version)) == 2

    render_patch(view, "/invoices/#{second.id}?q=no-matches")
    assert assigns(view).selected_invoice.id == second.id
    refute Enum.any?(assigns(view).activity_timeline, &(&1.type == :version))
  end

  defp assert_overview_reads do
    assert_received {:details, "canonical_versions", 1}
    assert_received {:details, "document_lines", 0}
    refute_received {:details, _, _}
  end

  def capture_detail(_, _, %{source: source, result: {:ok, %{num_rows: rows}}}, receiver)
      when source in ~w(canonical_versions document_lines finance_journal_entries audit_logs) do
    send(receiver, {:details, source, rows})
  end

  def capture_detail(_, _, _, _), do: :ok

  test "invoice editor resolves deep links and only loads the chosen customer's addresses", ctx do
    seed_directory(ctx.tenant)
    customer = customer!(ctx.tenant, "Sample Editor Customer")
    {:ok, view, _} = live(ctx.conn, "/invoices/new?customer_id=#{customer.id}")

    assert has_element?(
             view,
             "#customer-select-input[data-selected-label='Sample Editor Customer']"
           )

    assert assigns(view).selected_customer.id == customer.id
    assert is_list(assigns(view).selected_customer.addresses)
    refute Map.has_key?(assigns(view), :customers)

    input = element(view, "#customer-select-input")
    render_hook(input, "search", %{"value" => "special_100%"})
    render_hook(input, "keydown", %{"key" => "Enter"})
    assert has_element?(view, "#customer-select-input[data-selected-label='Directory 9999']")
    assert assigns(view).selected_customer.name == "Directory 9999"
    assert is_list(assigns(view).selected_customer.addresses)
  end

  def capture_directory(
        _,
        _,
        %{source: "finance_customers", query: query, result: {:ok, %{num_rows: count}}},
        receiver
      ) do
    send(receiver, {:directory, count, query})
  end

  def capture_directory(_, _, _, _), do: :ok

  defp seed_directory(tenant, count \\ 10_000) do
    Backfill.Repo.with_tenant(tenant.id, fn ->
      Backfill.Repo.query!(
        """
        INSERT INTO finance_customers (id, tenant_id, source_system, source_id, name, company_name, inserted_at, updated_at)
        SELECT gen_random_uuid(), $1::text::uuid, 'test', 'directory-' || n, 'Directory ' || n,
               CASE WHEN n = 9999 THEN 'special_100%' ELSE 'specialx1000' END, now(), now()
        FROM generate_series(1, $2::integer) AS n
        """,
        [tenant.id, count]
      )
    end)
  end

  test "a populated quote list batches customer labels once per render",
       ctx do
    customer = customer!(ctx.tenant)
    actor = Backfill.Actor.new(ctx.user, ctx.tenant, ctx.tenant_user)

    assert {:ok, %{document_id: quote_id}} =
             QuoteWorkflow.process(
               ctx.tenant,
               %{
                 "quote_id" => Ecto.UUID.generate(),
                 "source_system" => "manual",
                 "document_number" => "Q-LIST",
                 "issued_at" => "2026-01-02T00:00:00Z",
                 "customer_id" => customer.id,
                 "currency" => "USD",
                 "total_amount" => "10",
                 "lines" => [%{"description" => "Service", "amount" => "10"}]
               },
               actor: actor
             )

    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:backfill, :repo, :query],
        &__MODULE__.capture_query/4,
        {self(), "finance_customers"}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    conn = get(ctx.conn, "/quotes")
    assert length(list_queries()) == 1

    {:ok, view, _html} = live(conn)
    assert has_element?(view, "#quotes-table-row-#{quote_id}", customer.name)
    assert length(list_queries()) == 1
  end

  test "custom filter handlers load each list once per URL change", ctx do
    pages = [
      {"/expenses", "finance_expenses", %{"search" => "filtered"}},
      {"/items", "finance_items", %{"search" => "filtered"}},
      {"/sales-receipts", "finance_sales_receipts", %{"source" => "filtered"}},
      {"/vendor-bills", "finance_vendor_bills", %{"search" => "filtered"}}
    ]

    for {path, table, filters} <- pages do
      {:ok, view, _} = live(ctx.conn, path)
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:backfill, :repo, :query],
          &__MODULE__.capture_query/4,
          {self(), table}
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      render_click(view, "filter_change", filters)
      assert length(list_queries()) == 2, "#{path} should read one filtered page and its count"

      render_click(view, "clear_filters")
      assert length(list_queries()) == 2, "#{path} should read one unfiltered page and its count"

      :telemetry.detach(handler)
    end
  end

  test "customer Save shows the updated record and Save & Close returns to the list", ctx do
    customer = customer!(ctx.tenant)
    {:ok, view, _} = live(ctx.conn, "/customers/#{customer.id}/edit")
    result = render_submit(view, "save", %{"customer" => party_params(), "save_action" => "save"})
    {:ok, reopened, _} = follow_redirect(result, ctx.conn, "/customers/#{customer.id}")
    assert has_element?(reopened, "#customer-show")
    refute has_element?(reopened, "#customer-form")
    assert assigns(reopened).selected_customer.name == "Updated Party"

    render_patch(reopened, "/customers/#{customer.id}/edit")

    result =
      render_submit(reopened, "save", %{
        "customer" => party_params(),
        "save_action" => "save_and_close"
      })

    {:ok, closed, _} = follow_redirect(result, ctx.conn, "/customers")
    refute has_element?(closed, "#customer-show")
    assert has_element?(closed, "#customers-table-row-#{customer.id}")
  end

  test "vendor Save opens the saved record at its detail route", ctx do
    vendor = vendor!(ctx.tenant)
    {:ok, view, _} = live(ctx.conn, "/vendors/#{vendor.id}/edit")
    result = render_submit(view, "save", %{"vendor" => party_params(), "save_action" => "save"})
    {:ok, reopened, _} = follow_redirect(result, ctx.conn, "/vendors/#{vendor.id}")
    assert has_element?(reopened, "#assistant-page-context[data-id='#{vendor.id}']")
    refute has_element?(reopened, "#vendor-form")
    assert assigns(reopened).selected_vendor.name == "Updated Party"
  end

  test "bill Save opens the created detail and refreshes the surrounding list", ctx do
    TenantsFixtures.create_default_chart(ctx.tenant.id)
    vendor = vendor!(ctx.tenant)
    {:ok, view, _} = live(ctx.conn, "/vendor-bills/new")

    render_submit(view, "save", %{
      "bill" => %{
        "vendor_id" => vendor.id,
        "document_number" => "SAVED-BILL",
        "currency" => "USD",
        "bill_date" => "2026-10-01",
        "due_date" => "2026-10-31"
      },
      "lines" => %{
        "0" => %{
          "description" => "Services",
          "quantity" => "1",
          "rate" => "100.00",
          "amount" => "100.00"
        }
      },
      "save_action" => "save"
    })

    bill = assigns(view).selected_bill
    assert bill
    assert_patch(view, "/vendor-bills/#{bill.id}")
    assert has_element?(view, "#assistant-page-context[data-id='#{bill.id}']")
    refute has_element?(view, "#bill-form")
    assert assigns(view).form_mode == nil
    assert Enum.any?(assigns(view).bills, &(&1.id == bill.id))
  end

  @doc "Collect list SQL reads while exercising a complete LiveView event."
  def capture_query(_event, _measurements, %{query: query}, {target, table}) do
    if String.starts_with?(query, ["SELECT", ~s|WITH "#{table}" AS (SELECT|]) and
         Regex.match?(~r/FROM (?:"[^"]+"\.)?"#{Regex.escape(table)}"/, query) do
      send(target, {:list_query, query})
    end
  end

  defp list_queries(acc \\ []) do
    receive do
      {:list_query, query} -> list_queries([query | acc])
    after
      0 -> acc
    end
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp party_params do
    %{
      "name" => "Updated Party",
      "email" => "party@example.com",
      "phone" => "",
      "company_name" => "",
      "currency" => "USD",
      "tax_exempt" => ""
    }
  end

  defp customer!(tenant, name \\ "Test Customer") do
    Finance.create_canonical_customer!(
      %{
        tenant_id: tenant.id,
        canonical: %{
          "source_system" => "test",
          "source_id" => Ecto.UUID.generate(),
          "name" => name,
          "email" => "customer@example.com",
          "currency" => "USD"
        }
      },
      tenant: tenant.id
    )
  end

  defp vendor!(tenant) do
    Ledger.create_canonical_vendor!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: Ecto.UUID.generate(),
        name: "Test Vendor",
        currency: "USD"
      },
      tenant: tenant.id
    )
  end

  defp invoice!(tenant, number, customer_id \\ nil) do
    FinanceFixtures.create_canonical_invoice!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: Ecto.UUID.generate(),
        document_type: "invoice",
        document_number: number,
        customer_id: customer_id,
        approval_status: :approved,
        payment_status: :unpaid,
        currency: "USD",
        total_amount: Decimal.new("100.00"),
        document_date: ~D[2026-10-01],
        effective_date: ~D[2026-10-01],
        recorded_at: ~U[2026-10-01 00:00:00Z]
      },
      tenant: tenant.id
    )
  end
end
