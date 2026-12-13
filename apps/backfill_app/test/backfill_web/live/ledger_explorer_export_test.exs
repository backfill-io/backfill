# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerExportTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures, only: [gl_account!: 2]
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Backfill.Accounts.Authentication
  alias Backfill.Connectors.Csv.Exports
  alias Backfill.Csv.ExportFile
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{JournalEntry, JournalEntryLine}
  alias Backfill.SavedViews.DatasetExecutor
  alias Backfill.SavedViewsFixtures
  alias BackfillWeb.ExportPath

  setup context, do: register_and_log_in_user(context, native_session: true)

  test "every page downloads all lines of matching entries in the selected order", %{
    conn: conn,
    tenant: tenant
  } do
    count = ExportFile.batch_size() + 1
    job = Ecto.UUID.generate()
    {account, entries} = seed_entries(tenant, job, count)

    params = %{
      from: "2026-03-01",
      to: "2026-03-31",
      account: account.id,
      status: "posted",
      import_job_id: job
    }

    {:ok, view, _} = live(conn, ~p"/ledger?#{params}")

    # All dates and insertion times tie. The ID is the stable final sort key.
    expected = entries |> Enum.sort_by(& &1.id, :desc) |> expected_rows()
    assert download(conn, view, count) == expected

    view |> element("th[phx-value-field=memo]") |> render_click()
    refute has_element?(view, "a[href^='/downloads/csv_exports/']")
    ordered = entries |> Enum.sort_by(& &1.memo, :desc) |> expected_rows()
    assert download(conn, view, count) == ordered
    view |> element("button[phx-click=next_page]") |> render_click()
    assert render(view) =~ "Viewing 26"
    assert download(conn, view, count) == ordered

    view |> element("th[phx-value-field=memo]") |> render_click()
    assert download(conn, view, count) == entries |> Enum.sort_by(& &1.memo) |> expected_rows()
  end

  test "saved memo and currency filters select the same whole entries in the ledger and CSV", %{
    conn: conn,
    tenant: tenant
  } do
    {account, entries} = seed_entries(tenant, Ecto.UUID.generate(), 26)
    match = List.last(entries)

    Repo.with_tenant(tenant.id, fn ->
      Repo.update_all(
        from(e in JournalEntry, where: e.tenant_id == ^tenant.id and e.id == ^match.id),
        set: [functional_currency: "USD"]
      )

      # A matching debit must also include the other side of the journal.
      Repo.update_all(
        from(l in JournalEntryLine,
          where:
            l.tenant_id == ^tenant.id and l.journal_entry_id == ^match.id and l.line_number == 1
        ),
        set: [transaction_currency: "EUR"]
      )
    end)

    for {key, value, label} <- [
          {"search", "entry 26", "Memo contains “entry 26”"},
          {"functional_currency_filter", "usd", "Functional currency USD"},
          {"currency_filter", "eur", "Transaction currency EUR"}
        ] do
      saved =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :ledger_entries,
          filters: %{"account_filter" => account.id, key => value}
        })

      assert {:ok, %{rows: [row]}} = DatasetExecutor.execute(saved, tenant.id)
      assert row.id == match.id

      {:ok, view, _} = live(conn, ~p"/ledger")
      view |> element("button[phx-click=next_page]") |> render_click()
      assert render(view) =~ "Viewing 26"

      view
      |> element("button[phx-click=load_saved_view][phx-value-id='#{saved.id}']")
      |> render_click()

      assert has_element?(view, "#ledger-extra-filters", label)
      assert has_element?(view, "tr[phx-click=select_entry]", match.memo)
      assert download(conn, view, 1) == expected_rows([match])

      render_change(view, "filter_change", %{"status" => "posted"})
      refute has_element?(view, "a[href^='/downloads/csv_exports/']")
      assert download(conn, view, 1) == expected_rows([match])
    end
  end

  test "unfiltered downloads keep drafts without lines and exclude deleted and foreign entries",
       %{
         conn: conn,
         tenant: tenant
       } do
    other = Backfill.TenantsFixtures.tenant_fixture(%{name: "Other tenant"})
    time = ~U[2026-03-01 00:00:00.000000Z]

    for {id, memo, status} <- [
          {tenant.id, "Draft", :draft},
          {tenant.id, "Deleted", :deleted},
          {other.id, "Other", :draft}
        ] do
      Repo.with_tenant(id, fn ->
        Repo.insert_all(JournalEntry, [
          %{
            tenant_id: id,
            entry_date: ~D[2026-03-01],
            memo: memo,
            status: status,
            inserted_at: time,
            updated_at: time
          }
        ])
      end)
    end

    {:ok, view, _} = live(conn, ~p"/ledger")
    assert download(conn, view, 1) == [{"Draft", ""}]
  end

  test "an expired session cannot write a ledger download", %{conn: conn, tenant: tenant} do
    {:ok, view, _} = live(conn, ~p"/ledger")
    :ok = Authentication.delete_session_token(get_session(conn, :user_token))
    view |> element("button[phx-click=export_csv]") |> render_click()
    assert_redirect(view, "/log-in")
    refute File.exists?(Path.join(ExportPath.base_dir(), tenant.id))
  end

  defp expected_rows(entries) do
    for entry <- entries, code <- ["1000", "4000"], do: {entry.memo, code}
  end

  defp download(conn, view, count) do
    html = view |> element("button[phx-click=export_csv]") |> render_click()
    assert has_element?(view, "#flash-success", "Exported #{count} entries")

    [url] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a[href^='/downloads/csv_exports/']")
      |> LazyHTML.attribute("href")

    id = Path.basename(URI.parse(url).path)
    path = Exports.find_existing_file_path(conn.assigns.actor.tenant.id, id)
    on_exit(fn -> File.rm(path) end)
    csv = conn |> get(url) |> response(200)
    assert csv == File.read!(path)
    [_header | rows] = String.split(csv, "\n", trim: true)

    Enum.map(rows, fn row ->
      [_date, memo, account | _] = String.split(row, ",")
      {memo, account}
    end)
  end

  defp seed_entries(tenant, job, count) do
    cash = gl_account!(tenant, %{name: "Cash", code: "1000"})
    other = gl_account!(tenant, %{name: "Other", code: "1010"})
    offset = gl_account!(tenant, %{name: "Offset", code: "4000"})
    time = ~U[2026-04-01 00:00:00.000000Z]
    common = %{tenant_id: tenant.id, inserted_at: time, updated_at: time}

    base =
      Map.merge(common, %{
        entry_date: ~D[2026-03-01],
        status: :posted,
        metadata: %{"import_job_id" => job}
      })

    matches =
      for n <- 1..count, do: Map.merge(base, %{id: Ecto.UUID.generate(), memo: "Entry #{n}"})

    controls = [
      %{memo: "Before", entry_date: ~D[2026-02-28]},
      %{memo: "After", entry_date: ~D[2026-04-01]},
      %{memo: "Draft", status: :draft},
      %{memo: "Other job", metadata: %{}},
      %{memo: "Other account"}
    ]

    entries =
      matches ++ Enum.map(controls, &Map.merge(Map.put(base, :id, Ecto.UUID.generate()), &1))

    lines =
      Enum.flat_map(entries, fn entry ->
        debit = if entry.memo == "Other account", do: other, else: cash
        line = Map.put(common, :journal_entry_id, entry.id)
        # Insert in reverse order to check line ordering within each entry.
        [
          Map.merge(line, %{
            line_number: 2,
            account_id: offset.id,
            account_code: offset.code,
            credit_amount: Decimal.new(10)
          }),
          Map.merge(line, %{
            line_number: 1,
            account_id: debit.id,
            account_code: debit.code,
            debit_amount: Decimal.new(10)
          })
        ]
      end)

    Repo.with_tenant(tenant.id, fn ->
      Repo.insert_all(JournalEntry, entries)
      Repo.insert_all(JournalEntryLine, lines)
    end)

    {cash, matches}
  end
end
