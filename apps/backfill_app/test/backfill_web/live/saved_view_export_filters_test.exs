# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SavedViewExportFiltersTest do
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Domains.{Finance, Ledger, Platform, Procurement}
  alias Backfill.SavedViews.DatasetExecutor
  alias BackfillWeb.ExportPath

  setup [:register_and_log_in_user]

  for {scope, path} <- [
        {:quotes, "/quotes"},
        {:sales_orders, "/sales-orders"},
        {:purchase_orders, "/purchase-orders"}
      ] do
    test "#{scope} lists, datasets and CSV include the final microsecond of the issue day", %{
      conn: conn,
      tenant: tenant
    } do
      scope = unquote(scope)

      records =
        for {number, issued_at} <- [
              {"BEFORE", ~U[2026-04-01 23:59:59.999999Z]},
              {"START", ~U[2026-04-02 00:00:00.000000Z]},
              {"END", ~U[2026-04-02 23:59:59.999999Z]},
              {"AFTER", ~U[2026-04-03 00:00:00.000000Z]}
            ] do
          order(scope, tenant, number, %{issued_at: issued_at})
        end

      {:ok, view, _} = live(conn, unquote(path) <> "?from=2026-04-02&to=2026-04-02")

      for record <- records do
        expected = record.document_number in ~w(START END)
        assert has_element?(view, "tr[phx-value-id='#{record.id}']") == expected
      end

      saved = save_view(view, scope, conn.assigns.actor)
      legacy = %{saved | filters: %{"date_from" => "2026-04-02", "date_to" => "2026-04-02"}}

      for dataset <- [saved, legacy] do
        assert {:ok, %{rows: rows, total_count: 2}} = DatasetExecutor.execute(dataset, tenant.id)
        assert Enum.sort(Enum.map(rows, & &1["document_number"])) == ~w(END START)
      end

      assert [first, second] = export_rows(saved, conn.assigns.actor)
      assert first =~ "END"
      assert second =~ "START"
    end
  end

  for {scope, path, name_field, status} <- [
        {:quotes, "/quotes", :customer_name, "open"},
        {:purchase_orders, "/purchase-orders", :vendor_name, "approved"}
      ] do
    test "#{scope} preserve name search, status and import job through saving and export", %{
      conn: conn,
      tenant: tenant
    } do
      scope = unquote(scope)
      job = Ecto.UUID.generate()
      status = unquote(status)

      records =
        for {number, name, job_id, state} <- [
              {"INCLUDED", "North Market", job, status},
              {"OTHER-JOB", "North Market", Ecto.UUID.generate(), status},
              {"OTHER-NAME", "South Market", job, status},
              {"OTHER-STATUS", "North Market", job, "draft"}
            ] do
          order(scope, tenant, number, %{
            unquote(name_field) => name,
            metadata: %{"import_job_id" => job_id},
            status: state
          })
        end

      params = %{"q" => "north", "status" => status, "import_job_id" => job}
      {:ok, view, _} = live(conn, unquote(path) <> "?" <> URI.encode_query(params))
      saved = save_view(view, scope, conn.assigns.actor)
      assert saved.filters == params

      {:ok, reloaded, _} = live(conn, unquote(path))
      load_view(reloaded, saved, params)

      for record <- records do
        expected = record.document_number == "INCLUDED"
        assert has_element?(reloaded, "tr[phx-value-id='#{record.id}']") == expected
      end

      assert {:ok, %{rows: [%{"document_number" => "INCLUDED"}], total_count: 1}} =
               DatasetExecutor.execute(saved, tenant.id)

      assert [row] = export_rows(saved, conn.assigns.actor)
      assert row =~ "INCLUDED"
    end
  end

  test "quote filters restore legacy keys and prefer non-empty URL values on conflicts", %{
    conn: conn,
    tenant: tenant
  } do
    customer = customer(tenant, "quote-customer")

    for approval <- ["approved", "pending_approval"] do
      order(:quotes, tenant, "Q-#{approval}", %{
        customer_id: customer.id,
        status: "open",
        approval_status: approval
      })
    end

    saved =
      create_view(conn.assigns.actor, :quotes, %{
        "customer_filter" => customer.id,
        "search" => "Q-",
        "status_filter" => "open",
        "source_filter" => "api",
        "approval" => "pending_approval",
        "approval_status" => "approved",
        "from" => "",
        "date_from" => "2026-04-02",
        "to" => "2026-04-02",
        "date_to" => "2026-04-01"
      })

    {:ok, view, _} = live(conn, ~p"/quotes")

    load_view(view, saved, %{
      "customer_id" => customer.id,
      "q" => "Q-",
      "status" => "open",
      "source" => "api",
      "approval" => "pending_approval",
      "from" => "2026-04-02",
      "to" => "2026-04-02"
    })

    assert has_element?(view, "tr[phx-value-id]", "Q-pending_approval")
    refute has_element?(view, "tr[phx-value-id]", "Q-approved")

    assert {:ok, %{rows: [%{"document_number" => "Q-pending_approval"}], total_count: 1}} =
             DatasetExecutor.execute(saved, tenant.id)
  end

  test "invoice URL filters select the same rows on reload, across pages and in the full CSV", %{
    conn: conn,
    tenant: tenant
  } do
    invoice(tenant, "MATCH-1")
    invoice(tenant, "INV-2", source_id: "match-source", document_date: ~D[2026-04-30])
    invoice(tenant, "OTHER")
    invoice(tenant, "MATCH-3", source_system: "manual")
    invoice(tenant, "MATCH-4", payment_status: :unpaid)
    invoice(tenant, "MATCH-5", document_date: ~D[2026-03-31])
    invoice(tenant, "MATCH-6", document_date: ~D[2026-05-01])

    params = %{
      "q" => "match",
      "status" => "paid",
      "source" => "api",
      "from" => "2026-04-01",
      "to" => "2026-04-30"
    }

    {:ok, view, _} = live(conn, ~p"/invoices?#{params}")
    saved = save_view(view, :invoices, conn.assigns.actor)
    assert saved.filters == params

    {:ok, reloaded, _} = live(conn, ~p"/invoices")
    html = load_view(reloaded, saved, params)
    assert html =~ "MATCH-1"
    assert html =~ "INV-2"
    refute html =~ "MATCH-4"

    assert {:ok, %{rows: [%{"document_number" => "INV-2"}], total_count: 2}} =
             DatasetExecutor.execute(saved, tenant.id, limit: 1)

    assert {:ok, %{rows: [%{"document_number" => "MATCH-1"}], total_count: 2}} =
             DatasetExecutor.execute(saved, tenant.id, limit: 1, offset: 1)

    assert [first, second] = export_rows(saved, conn.assigns.actor)
    assert first =~ "INV-2"
    assert second =~ "MATCH-1"
  end

  test "legacy invoice keys restore approval status and all other filters", %{
    conn: conn,
    tenant: tenant
  } do
    invoice(tenant, "INV-1")
    invoice(tenant, "INV-2", approval_status: :draft)
    invoice(tenant, "INV-3", source_system: "manual")
    invoice(tenant, "OTHER")
    invoice(tenant, "INV-4", document_date: ~D[2026-03-31])
    invoice(tenant, "INV-5", document_date: ~D[2026-04-02])

    saved =
      create_view(conn.assigns.actor, :invoices, %{
        "search" => "inv-",
        "status_filter" => "approved",
        "source_filter" => "api",
        "date_from" => "2026-04-01",
        "date_to" => "2026-04-01"
      })

    {:ok, view, _} = live(conn, ~p"/invoices")

    load_view(view, saved, %{
      "q" => "inv-",
      "status" => "approved",
      "source" => "api",
      "from" => "2026-04-01",
      "to" => "2026-04-01"
    })

    assert {:ok, %{rows: [%{"document_number" => "INV-1"}], total_count: 1}} =
             DatasetExecutor.execute(saved, tenant.id)
  end

  test "payment searches match invoice and customer references on reload and in exports", %{
    conn: conn,
    tenant: tenant
  } do
    customer = customer(tenant, "customer-a")
    other = customer(tenant, "customer-b")
    time = ~U[2026-04-01 12:00:00Z]
    job_id = Ecto.UUID.generate()
    payment(tenant, "PAY-1", customer.id, job_id, time, "invoice-123")
    payment(tenant, "PAY-2", other.id, job_id, time, "invoice-456")

    for search <- ["invoice-123", customer.id] do
      saved = create_view(conn.assigns.actor, :payments, %{"q" => search, "search" => "PAY-2"})
      {:ok, view, _} = live(conn, ~p"/payments")
      html = load_view(view, saved, %{"q" => search})
      assert html =~ "PAY-1"
      refute html =~ "PAY-2"
      assert [line] = export_rows(saved, conn.assigns.actor)
      assert line =~ "PAY-1"
      Platform.destroy_saved_view!(saved, tenant: tenant.id, actor: conn.assigns.actor)
    end
  end

  test "payment views retain customer and import job IDs through the final microsecond of the day",
       %{
         conn: conn,
         tenant: tenant
       } do
    customer = customer(tenant, "customer-a")
    other = customer(tenant, "customer-b")
    job_id = Ecto.UUID.generate()

    payment(tenant, "PAY-1", customer.id, job_id, ~U[2026-04-01 23:59:59.999999Z])
    payment(tenant, "PAY-2", other.id, job_id, ~U[2026-04-01 12:00:00Z])
    payment(tenant, "PAY-3", customer.id, Ecto.UUID.generate(), ~U[2026-04-01 12:00:00Z])
    payment(tenant, "PAY-4", customer.id, job_id, ~U[2026-04-02 00:00:00Z])
    payment(tenant, "PAY-5", customer.id, job_id, ~U[2026-03-31 23:59:59.999999Z])
    payment(tenant, "OTHER", customer.id, job_id, ~U[2026-04-01 12:00:00Z])

    params = %{
      "customer_id" => customer.id,
      "import_job_id" => job_id,
      "from" => "2026-04-01",
      "to" => "2026-04-01",
      "q" => "pay-"
    }

    {:ok, view, _} = live(conn, ~p"/payments?#{params}")
    saved = save_view(view, :payments, conn.assigns.actor)

    assert saved.filters == %{
             "customer_id" => customer.id,
             "import_job_id" => job_id,
             "date_from" => "2026-04-01",
             "date_to" => "2026-04-01",
             "search" => "pay-"
           }

    {:ok, reloaded, _} = live(conn, ~p"/payments")
    html = load_view(reloaded, saved, params)
    assert html =~ "PAY-1"
    for n <- 2..5, do: refute(html =~ "PAY-#{n}")

    assert {:ok, %{rows: [%{"payment_number" => "PAY-1"}], total_count: 1}} =
             DatasetExecutor.execute(saved, tenant.id)

    assert [line] = export_rows(saved, conn.assigns.actor)
    assert line =~ "PAY-1"

    render_change(reloaded, "filter_change", %{"status" => "completed"})

    updated =
      reloaded |> assert_patch() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert Map.take(updated, Map.keys(params)) == params
  end

  test "a ledger view selects whole entries by account and posting date", %{
    conn: conn,
    tenant: tenant
  } do
    Backfill.TenantsFixtures.create_default_chart(tenant.id)
    accounts = Ledger.list_canonical_accounts!(tenant: tenant.id) |> Map.new(&{&1.code, &1.id})
    cash = accounts["1000"]
    revenue = accounts["4000"]
    job = Ecto.UUID.generate()
    entry(tenant, "Included", cash, revenue, ~D[2026-04-01], job: job)
    entry(tenant, "Other job", cash, revenue, ~D[2026-04-01])
    entry(tenant, "Other account", accounts["1010"], revenue, ~D[2026-04-01], job: job)
    entry(tenant, "Before", cash, revenue, ~D[2026-03-31], job: job)
    entry(tenant, "After", cash, revenue, ~D[2026-04-02], job: job)

    params = %{
      "account" => cash,
      "from" => "2026-04-01",
      "to" => "2026-04-01",
      "import_job_id" => job
    }

    {:ok, view, _} = live(conn, ~p"/ledger?#{params}")
    saved = save_view(view, :ledger_entries, conn.assigns.actor)
    assert saved.filters["account_filter"] == cash
    assert saved.filters["import_job_id"] == job

    {:ok, reloaded, _} = live(conn, ~p"/ledger")
    load_view(reloaded, saved, params)

    assert {:ok, %{rows: [%{memo: "Included"}], total_count: 1}} =
             DatasetExecutor.execute(saved, tenant.id)

    assert [line] = export_rows(saved, conn.assigns.actor)
    assert line =~ "Included"

    render_change(reloaded, "filter_change", %{"status" => "posted"})

    assert patch_params(reloaded) == Map.put(params, "status", "posted")
  end

  test "trial balance views round trip the as-of date and still accept as_of_date", %{
    conn: conn,
    tenant: tenant
  } do
    Backfill.TenantsFixtures.create_default_chart(tenant.id)
    accounts = Ledger.list_canonical_accounts!(tenant: tenant.id) |> Map.new(&{&1.code, &1.id})
    entry(tenant, "Included", accounts["1000"], accounts["4000"], ~D[2026-04-30])
    entry(tenant, "After", accounts["1010"], accounts["4000"], ~D[2026-05-01])

    {:ok, view, _} = live(conn, ~p"/ledger/trial-balance?as_of=2026-04-30")
    saved = save_view(view, :ledger_trial_balance, conn.assigns.actor)
    assert saved.filters == %{"as_of" => "2026-04-30"}

    legacy =
      create_view(conn.assigns.actor, :ledger_trial_balance, %{"as_of_date" => "2026-04-30"})

    {:ok, reloaded, _} = live(conn, ~p"/ledger")

    reloaded
    |> element("button[phx-click=view_change][phx-value-view=trial_balance]")
    |> render_click()

    assert_patch(reloaded, ~p"/ledger/trial-balance")

    for record <- [saved, legacy] do
      load_view(reloaded, record, %{"as_of" => "2026-04-30"})

      assert has_element?(reloaded, "input[name=as_of][value='2026-04-30']")

      assert {:ok, %{as_of_date: ~D[2026-04-30], rows: rows}} =
               DatasetExecutor.execute(record, tenant.id)

      assert Enum.map(rows, & &1.account_code) == ["1000", "4000"]
      assert [cash, revenue] = export_rows(record, conn.assigns.actor)
      assert cash =~ "1000"
      assert revenue =~ "4000"

      reloaded |> element("button[phx-click=clear_saved_view]") |> render_click()
      assert_patch(reloaded, "/ledger/trial-balance")
    end
  end

  test "trial balance dimensions survive saving, export, date changes and account activity", %{
    conn: conn,
    tenant: tenant
  } do
    Backfill.TenantsFixtures.create_default_chart(tenant.id)
    accounts = Ledger.list_canonical_accounts!(tenant: tenant.id) |> Map.new(&{&1.code, &1.id})
    cash = accounts["1000"]
    revenue = accounts["4000"]

    # Classifying only the debit is valid and produces a one-sided report.
    entry(tenant, "Included", cash, revenue, ~D[2026-04-01],
      dimensions: %{"class" => "retail", "location" => "north"}
    )

    entry(tenant, "Other location", cash, revenue, ~D[2026-04-01],
      dimensions: %{"class" => "retail", "location" => "south"}
    )

    entry(tenant, "Other class", cash, revenue, ~D[2026-04-01],
      dimensions: %{"class" => "service", "location" => "north"}
    )

    filters = %{
      "as_of" => "2026-04-30",
      "dimension_class" => "retail",
      "dimension_location" => "north"
    }

    {:ok, view, _} = live(conn, ~p"/ledger/trial-balance?#{filters}")
    saved = save_view(view, :ledger_trial_balance, conn.assigns.actor)
    assert saved.filters == filters

    assert {:ok, %{rows: [row], balanced: false}} = DatasetExecutor.execute(saved, tenant.id)
    assert row.account_code == "1000"
    assert Decimal.eq?(row.debit_balance, "25")
    assert [line] = export_rows(saved, conn.assigns.actor)
    assert line =~ "1000"

    {:ok, reloaded, _} = live(conn, ~p"/ledger/trial-balance")
    load_view(reloaded, saved, filters)
    reloaded |> element("tr[phx-value-account_id='#{cash}']") |> render_click()
    assert has_element?(reloaded, "#trial-balance-activity", "Included")
    refute has_element?(reloaded, "#trial-balance-activity", "Other location")
    refute has_element?(reloaded, "#trial-balance-activity", "Other class")
    assert has_element?(reloaded, "#trial-balance-activity", "25.00")
    refute has_element?(reloaded, "#trial-balance-activity", "75.00")
    assert_patch(reloaded, ~p"/ledger/trial-balance/#{cash}?#{filters}")
    reloaded |> element("button[phx-click=trial_balance_clear_account]") |> render_click()
    assert_patch(reloaded, ~p"/ledger/trial-balance?#{filters}")
    render_change(reloaded, "trial_balance_change", %{"as_of" => "2026-05-01"})
    assert patch_params(reloaded) == Map.put(filters, "as_of", "2026-05-01")
  end

  test "ledger views retain memo and currency filters when saved again", %{conn: conn} do
    filters = %{
      "search" => "Entry",
      "functional_currency" => "USD",
      "transaction_currency" => "EUR"
    }

    {:ok, view, _} = live(conn, ~p"/ledger?#{filters}")
    saved = save_view(view, :ledger_entries, conn.assigns.actor)
    assert saved.filters == filters

    {:ok, reloaded, _} = live(conn, ~p"/ledger")
    load_view(reloaded, saved, filters)
    reloaded |> element("button[phx-click=clear_filters]") |> render_click()
    refute has_element?(reloaded, "#ledger-extra-filters")
  end

  defp order(scope, tenant, number, overrides) do
    attrs = %{
      tenant_id: tenant.id,
      source_system: "api",
      source_id: number,
      document_number: number,
      currency: "USD",
      total_amount: Decimal.new("25.00"),
      issued_at: ~U[2026-04-02 12:00:00Z]
    }

    attrs = Map.merge(attrs, overrides)
    opts = [tenant: tenant.id, authorize?: false]

    case scope do
      :quotes -> ingest_quote!(attrs, opts)
      :sales_orders -> Procurement.create_canonical_sales_order!(attrs, opts)
      :purchase_orders -> ingest_purchase_order!(attrs, opts)
    end
  end

  defp save_view(view, scope, actor) do
    view |> element("button[phx-click=open_save_view_modal]") |> render_click()

    view
    |> form("form[phx-submit=save_current_view]", %{"name" => "Filtered view"})
    |> render_submit()

    [saved] = Platform.list_saved_views_for_scope!(scope, tenant: actor.tenant.id, actor: actor)
    saved
  end

  defp create_view(actor, scope, filters) do
    Platform.create_saved_view!(
      %{tenant_id: actor.tenant.id, scope: scope, name: "Existing view", filters: filters},
      tenant: actor.tenant.id,
      actor: actor
    )
  end

  defp load_view(view, saved, params) do
    view
    |> element("button[phx-click=load_saved_view][phx-value-id='#{saved.id}']")
    |> render_click()

    uri = view |> assert_patch() |> URI.parse()
    assert URI.decode_query(uri.query) == params
    if saved.scope == :ledger_entries, do: assert(uri.path == "/ledger")
    if saved.scope == :ledger_trial_balance, do: assert(uri.path == "/ledger/trial-balance")

    render(view)
  end

  defp patch_params(view) do
    view |> assert_patch() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
  end

  defp export_rows(saved, actor) do
    assert {:ok, _id, file, count} = DatasetExecutor.export(saved, actor, "dataset")
    path = Path.join([ExportPath.base_dir(), saved.tenant_id, file])
    on_exit(fn -> File.rm(path) end)
    [_header | rows] = path |> File.read!() |> String.split("\n", trim: true)
    assert length(rows) == count
    rows
  end

  defp invoice(tenant, number, opts \\ []) do
    attrs = %{
      tenant_id: tenant.id,
      source_system: "api",
      source_id: number,
      document_number: number,
      document_type: "finance.invoice",
      document_date: ~D[2026-04-01],
      recorded_at: ~U[2026-04-01 12:00:00Z],
      approval_status: :approved,
      payment_status: :paid,
      currency: "USD",
      total_amount: Decimal.new("25.00")
    }

    create_canonical_invoice!(Map.merge(attrs, Map.new(opts)), tenant: tenant.id)
  end

  defp customer(tenant, id) do
    Finance.create_canonical_customer!(
      %{
        tenant_id: tenant.id,
        canonical: %{"source_id" => id, "source_system" => "api", "name" => id}
      },
      tenant: tenant.id
    )
  end

  defp payment(tenant, id, customer_id, job_id, occurred_at, invoice_id \\ nil) do
    create_canonical_payment!(
      %{
        tenant_id: tenant.id,
        canonical: %{
          "source_system" => "api",
          "source_id" => id,
          "customer_id" => customer_id,
          "invoice_id" => invoice_id,
          "metadata" => %{"import_job_id" => job_id},
          "status" => "completed",
          "amount" => "25.00",
          "currency" => "USD",
          "occurred_at" => occurred_at
        }
      },
      tenant: tenant.id
    )
  end

  defp entry(tenant, memo, debit, credit, date, opts \\ []) do
    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant.id,
        entry_date: date,
        metadata: %{"import_job_id" => opts[:job]},
        memo: memo,
        status: :posted,
        currency: "USD",
        lines: [
          %{
            tenant_id: tenant.id,
            line_number: 1,
            account_id: debit,
            dimensions: Keyword.get(opts, :dimensions, %{}),
            debit_amount: Decimal.new(25)
          },
          %{
            tenant_id: tenant.id,
            line_number: 2,
            account_id: credit,
            credit_amount: Decimal.new(25)
          }
        ]
      },
      tenant: tenant.id
    )
  end
end
