# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterExportTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Csv.ExportFile
  alias Backfill.Domains.{Ledger, Platform}
  alias Backfill.Ledger.JournalEntryReversal
  alias BackfillWeb.AccountRegisterLive.Data
  alias BackfillWeb.ExportPath

  setup context, do: register_and_log_in_user(context, native_session: true)

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)
    cash = gl_account!(tenant, %{name: "Cash"})
    offset = gl_account!(tenant, %{name: "Offset"})
    directory = Path.join(ExportPath.base_dir(), tenant.id)
    on_exit(fn -> File.rmdir(directory) end)
    %{cash: cash, offset: offset, directory: directory}
  end

  test "different pages download all matching lines with the same signed book balances", ctx do
    count = ExportFile.batch_size() + 1
    credit!(ctx, ~D[2025-12-31], "Opening", [9])
    original = credit!(ctx, ~D[2026-01-01], "Original", [10])
    credit!(ctx, ~D[2026-01-02], "Payment", List.duplicate(1, count))
    credit!(ctx, ~D[2026-01-03], "Draft", [200], :draft)
    reverse!(ctx, original, ~D[2026-01-04])
    credit!(ctx, ~D[2026-02-01], "Outside", [5])

    path = ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-01-01&end_date=2026-01-31"
    {:ok, view, _} = live(ctx.conn, path <> "&sort=asc&status=posted")
    first = download(ctx, view, count)

    for {row, i} <- Enum.with_index(first, 1) do
      assert row["memo"] == "Payment #{i}"
      assert row["status"] == "posted"
      assert Decimal.equal?(Decimal.new(row["running_balance"]), -19 - i)
      assert row["functional_running_balance"] == row["running_balance"]
    end

    view |> element("#list-page-pagination button[phx-click=next_page]") |> render_click()
    assert has_element?(view, "#list-page-pagination", "51–100")
    assert has_element?(view, "a[href^='/downloads/csv_exports/']")
    assert download(ctx, view, count) == first

    # Although separated by more than one cursor batch, the two sides of the
    # reversal stay together at the original's position. Each keeps its balance.
    render_patch(view, path <> "&sort=desc&page=2")
    refute has_element?(view, "a[href^='/downloads/csv_exports/']")
    [draft | rest] = download(ctx, view, count + 3)
    assert draft["memo"] == "Draft 1"
    assert Decimal.equal?(Decimal.new(draft["running_balance"]), -19 - count)
    assert {payments, [original_row, reversal_row]} = Enum.split(rest, count)
    assert payments == Enum.reverse(first)
    assert original_row["memo"] == "Original 1"
    assert reversal_row["memo"] == "Reversal: Original 1"
    assert Decimal.equal?(Decimal.new(original_row["running_balance"]), -19)
    assert Decimal.equal?(Decimal.new(reversal_row["running_balance"]), -9 - count)
  end

  test "changing sort or dates hides the old register download", ctx do
    credit!(ctx, ~D[2026-01-01], "First", [3])
    credit!(ctx, ~D[2026-01-02], "Second", [5])
    path = ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-01-01&end_date=2026-01-31"
    {:ok, view, _} = live(ctx.conn, path <> "&sort=asc")
    assert [first, second] = download(ctx, view, 2)

    view |> element("[phx-click=toggle_date_sort]") |> render_click()
    refute has_element?(view, "a[href^='/downloads/csv_exports/']")
    assert download(ctx, view, 2) == [second, first]

    render_patch(
      view,
      ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-01-01&end_date=2026-01-01"
    )

    refute has_element?(view, "a[href^='/downloads/csv_exports/']")
    assert download(ctx, view, 1) == [first]
  end

  test "multi-line reversals keep every line in date and line order", ctx do
    original = credit!(ctx, ~D[2026-01-01], "Charge", [5, 7])
    reverse!(ctx, original, ~D[2026-01-03])
    credit!(ctx, ~D[2026-01-02], "Excluded", [1])

    {:ok, view, _} =
      live(
        ctx.conn,
        ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-01-01&end_date=2026-01-31&status=reversed&sort=desc"
      )

    assert Enum.map(download(ctx, view, 4), & &1["memo"]) ==
             ["Reversal: Charge 2", "Reversal: Charge 1", "Charge 2", "Charge 1"]
  end

  test "selectable reversals retain their own position during reconciliation", ctx do
    original = credit!(ctx, ~D[2026-01-01], "Charge", [5])
    reverse!(ctx, original, ~D[2026-02-03])
    credit!(ctx, ~D[2026-02-05], "Later", List.duplicate(1, 50))
    statement = reconciliation!(ctx.tenant, ctx.cash)
    {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts/#{ctx.cash.id}")
    send(view.pid, {:reconciliation_started, statement})

    # Only the original falls in the statement period. Both lines are off the
    # open page, so eligibility must be checked again for the export.
    render_patch(
      view,
      ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-01-01&end_date=2026-02-28"
    )

    [reversal, original] = Enum.drop(download(ctx, view, 52), 50)
    assert reversal["memo"] == "Reversal: Charge 1"
    assert original["memo"] == "Charge 1"
  end

  test "an out-of-tenant statement fails eligibility and leaves no partial download", ctx do
    credit!(ctx, ~D[2026-01-01], "Payment", [5])
    statement = reconciliation!(ctx.tenant, ctx.cash)

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        tenant: ctx.tenant,
        account: ctx.cash,
        actor: ctx.conn.assigns.actor,
        start_date: ~D[2026-01-01],
        end_date: ~D[2026-01-31],
        sort_order: :asc,
        status_filter: "",
        reconciliation: %{statement | tenant_id: Ecto.UUID.generate()},
        page_size: 50,
        cleared_ids: MapSet.new()
      }
    }

    {:noreply, result} = Data.handle_export_csv(socket)
    assert result.assigns.flash["error"] == "Could not export transactions"
    assert is_nil(result.assigns.last_csv_export)
    assert File.ls!(ctx.directory) == []
  end

  test "no matches clear a previous download and leave no extra file", ctx do
    credit!(ctx, ~D[2026-01-01], "Payment", [5])
    path = ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-01-01&end_date=2026-01-31"
    {:ok, view, _} = live(ctx.conn, path)
    download(ctx, view, 1)
    render_patch(view, path <> "&status=draft")
    refute has_element?(view, "a[href^='/downloads/csv_exports/']")
    view |> element("button[phx-click=export_csv]") |> render_click()

    assert has_element?(view, "#flash-info", "No transactions to export")
    refute has_element?(view, "a[href^='/downloads/csv_exports/']")
    assert [_] = File.ls!(ctx.directory)
  end

  test "a revoked membership cannot export from an open register", ctx do
    credit!(ctx, ~D[2026-01-01], "Payment", [5])

    {:ok, view, _} =
      live(
        ctx.conn,
        ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-01-01&end_date=2026-01-31"
      )

    Platform.destroy_tenant_user!(ctx.tenant_user, tenant: ctx.tenant.id, authorize?: false)
    view |> element("button[phx-click=export_csv]") |> render_click()

    assert_redirect(view, "/log-in")
    refute File.exists?(ctx.directory)
  end

  defp download(ctx, view, count) do
    html = view |> element("button[phx-click=export_csv]") |> render_click()
    assert has_element?(view, "#flash-success", "Exported #{count} transactions")

    [url] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a[href^='/downloads/csv_exports/']")
      |> LazyHTML.attribute("href")

    id = Path.basename(URI.parse(url).path)
    path = Path.join(ctx.directory, "account_register_export_#{id}.csv")
    on_exit(fn -> File.rm(path) end)

    csv = ctx.conn |> get(url) |> response(200)
    assert csv == File.read!(path)
    [header | rows] = String.split(csv, "\n", trim: true)
    columns = String.split(header, ",")
    assert length(rows) == count
    Enum.map(rows, &Map.new(Enum.zip(columns, String.split(&1, ","))))
  end

  defp credit!(ctx, date, memo, amounts, status \\ :posted) do
    credits =
      for {amount, i} <- Enum.with_index(amounts, 1) do
        %{line_number: i, account_id: ctx.cash.id, credit_amount: amount, memo: "#{memo} #{i}"}
      end

    offset = %{
      line_number: length(credits) + 1,
      account_id: ctx.offset.id,
      debit_amount: Enum.sum(amounts)
    }

    Ledger.create_journal_entry!(
      %{tenant_id: ctx.tenant.id, entry_date: date, status: status, lines: credits ++ [offset]},
      tenant: ctx.tenant.id
    )
  end

  defp reverse!(ctx, original, date) do
    opts = [tenant: ctx.tenant.id]

    original
    |> Ash.load!(:lines, opts)
    |> JournalEntryReversal.build_reversal_attrs(ctx.tenant.id, entry_date: date)
    |> Ledger.create_journal_entry!(opts)

    Ledger.mark_reversed_journal_entry!(original, opts)
  end
end
