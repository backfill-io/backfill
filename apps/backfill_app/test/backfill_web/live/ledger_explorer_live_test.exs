# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLiveTest do
  use BackfillWeb.ConnCase
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Backfill.DataCase
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.Ledger
  alias Backfill.FinanceFixtures
  alias Backfill.Inbound.Finance.JournalEntryWorkflow
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, LedgerMutationGroup}
  alias Backfill.Resources.Finance.{JournalEntry, JournalEntryLine}
  alias Backfill.Tenants
  alias Backfill.Workers.RunPoliciesWorker
  alias BackfillWeb.LedgerExplorerLive.EntryForm

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    # Create accounts needed for journal entry tests
    [inventory_account, revenue_account] = create_test_accounts(tenant.id)
    {:ok, inventory_account: inventory_account, revenue_account: revenue_account}
  end

  describe "mount and display" do
    test "renders ledger explorer page", %{conn: conn, tenant: _tenant} do
      {:ok, _view, html} = live(conn, ~p"/ledger")

      assert html =~ "Ledger Explorer"
      assert html =~ "Export"
    end

    test "shows empty state when no entries exist", %{conn: conn, tenant: _tenant} do
      {:ok, _view, html} = live(conn, ~p"/ledger")

      assert html =~ "No journal entries found"
    end

    test "shows filter controls", %{conn: conn, tenant: _tenant} do
      {:ok, _view, html} = live(conn, ~p"/ledger")

      # Date filter uses a DateRangePicker with label "Date"
      assert html =~ "Date"
      assert html =~ "All accounts"
      assert html =~ "All Statuses"
    end
  end

  describe "with journal entries" do
    setup %{tenant: tenant} do
      entry = create_journal_entry(tenant.id)
      {:ok, entry: entry}
    end

    test "displays journal entries in list", %{conn: conn, tenant: _tenant, entry: entry} do
      {:ok, _view, html} = live(conn, ~p"/ledger")

      # Dates are formatted as "Feb 17, 2026" not ISO8601
      assert html =~ Calendar.strftime(entry.entry_date, "%b %d, %Y")
      assert html =~ entry.memo
    end

    test "can select an entry to view details", %{conn: conn, tenant: _tenant, entry: entry} do
      {:ok, view, _html} = live(conn, ~p"/ledger")

      html =
        view
        |> element(~s(tr[phx-value-id="#{entry.id}"]))
        |> render_click()

      assert_patch(view, ~p"/ledger/entries/#{entry.id}")
      assert html =~ "Journal Lines"
      assert html =~ "Functional Debits"
      assert html =~ "Functional Credits"
      assert html =~ "overflow-x-auto"
      assert html =~ "min-w-[720px]"
    end

    test "can close entry detail view", %{conn: conn, tenant: _tenant, entry: entry} do
      {:ok, view, _html} = live(conn, ~p"/ledger/entries/#{entry.id}")

      # Close button uses JS.hide + JS.push("close_detail"), use the close_detail event directly
      html = view |> render_click("close_detail")

      assert_patch(view, ~p"/ledger")
      refute html =~ "Journal Lines"
    end

    test "entry and form paths keep filters through open, edit and close", %{
      conn: conn,
      tenant: tenant
    } do
      entry = create_journal_entry(tenant.id, %{status: "draft"})
      filters = %{account: hd(entry.lines).account_id, status: "draft"}
      index = ~p"/ledger?#{filters}"
      detail = ~p"/ledger/entries/#{entry.id}?#{filters}"
      edit = ~p"/ledger/entries/#{entry.id}/edit?#{filters}"
      duplicate = ~p"/ledger/entries/#{entry.id}/duplicate?#{filters}"
      new_entry = ~p"/ledger/entries/new?#{filters}"

      {:ok, view, _} = live(conn, index)
      assert has_element?(view, "a[href='#{new_entry}']", "New Entry")
      view |> element("tr[phx-value-id='#{entry.id}']") |> render_click()
      assert_patch(view, detail)
      assert has_element?(view, "a[href='#{duplicate}']", "Duplicate")
      view |> element("a[href='#{edit}']", "Edit") |> render_click()
      assert_patch(view, edit)
      assert has_element?(view, "#entry-form")
      assert has_element?(view, "a[href='#{detail}']", "Cancel")
      render_click(view, "close_detail")
      assert_patch(view, index)
      refute has_element?(view, "#ledger-detail-pane")
    end
  end

  describe "filtering" do
    setup %{tenant: tenant} do
      today = Date.utc_today()
      yesterday = Date.add(today, -1)

      entry_today = create_journal_entry(tenant.id, %{entry_date: today, memo: "Today Entry"})

      entry_yesterday =
        create_journal_entry(tenant.id, %{entry_date: yesterday, memo: "Yesterday Entry"})

      {:ok, entry_today: entry_today, entry_yesterday: entry_yesterday, today: today}
    end

    test "filters by date range", %{conn: conn, tenant: _tenant, today: today} do
      # Use URL params to filter by date
      {:ok, _view, html} = live(conn, ~p"/ledger?from=#{Date.to_iso8601(today)}")

      assert html =~ "Today Entry"
    end

    test "can clear filters", %{conn: conn, tenant: _tenant} do
      {:ok, view, _html} =
        live(conn, ~p"/ledger?from=2024-01-01&status=draft")

      html =
        view
        |> element(~s(button[phx-click="clear_filters"]))
        |> render_click()

      # Should show all entries after clearing
      assert html =~ "Ledger Explorer"
    end

    test "filters by status", %{conn: conn, tenant: tenant} do
      create_journal_entry(tenant.id, %{status: "draft", memo: "Draft Entry"})
      create_journal_entry(tenant.id, %{status: "posted", memo: "Posted Entry"})

      {:ok, view, _html} = live(conn, ~p"/ledger")

      html =
        view
        |> form(~s(form[phx-change="filter_change"]), %{"status" => "posted"})
        |> render_change()

      assert html =~ "Posted Entry"
    end
  end

  describe "CSV export" do
    test "offers a signed CSV download", %{
      conn: conn,
      tenant: tenant,
      user: user,
      tenant_user: member
    } do
      create_journal_entry(tenant.id)
      conn = log_in_user(conn, user, tenant, member, native_session: true)
      {:ok, view, _html} = live(conn, ~p"/ledger")
      view |> element(~s(button[phx-click="export_csv"])) |> render_click()
      assert has_element?(view, "a[href^='/downloads/csv_exports/']", "Download")
    end
  end

  describe "pagination" do
    test "shows pagination when entries exceed per page limit", %{conn: conn, tenant: tenant} do
      # Create more than 25 entries (the per_page limit)
      for i <- 1..30 do
        create_journal_entry(tenant.id, %{memo: "Entry #{i}"})
      end

      {:ok, _view, html} = live(conn, ~p"/ledger")

      # Pagination shows "Viewing X-Y of Z entries"
      assert html =~ "Viewing"
      assert html =~ "of 30 entries"
    end

    test "can navigate to next page", %{conn: conn, tenant: tenant} do
      for i <- 1..30 do
        create_journal_entry(tenant.id, %{memo: "Entry #{i}"})
      end

      {:ok, view, _html} = live(conn, ~p"/ledger")

      html =
        view
        |> element(~s(button[phx-click="next_page"]))
        |> render_click()

      # After navigating to page 2, should show entries 26-30
      assert html =~ "Viewing 26"
    end
  end

  describe "entry detail" do
    test "shows balance warning for unbalanced entries", %{conn: conn, tenant: tenant} do
      entry = create_unbalanced_entry(tenant.id)

      {:ok, _view, html} = live(conn, ~p"/ledger/entries/#{entry.id}")

      assert html =~ "Entry is unbalanced"
    end

    test "displays journal lines in detail view", %{conn: conn, tenant: tenant} do
      entry = create_journal_entry(tenant.id)

      {:ok, _view, html} = live(conn, ~p"/ledger/entries/#{entry.id}")

      assert html =~ "Revenue"
      assert html =~ "Inventory"
      assert html =~ "overflow-x-auto"
      assert html =~ "min-w-[720px]"
    end
  end

  describe "new journal entry form" do
    test "opens new entry form at its own route", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/ledger/entries/new")

      assert html =~ "New Journal Entry"
      assert html =~ "entry_date"
      assert html =~ "Entry Number"
      assert html =~ "Memo"
      assert html =~ "Line Items"
    end

    test "creates a new balanced journal entry", %{
      conn: conn,
      tenant: tenant,
      revenue_account: revenue_account,
      inventory_account: inventory_account
    } do
      {:ok, view, _html} = live(conn, ~p"/ledger/entries/new")

      # Select accounts using the searchable select events (must use account UUIDs)
      view
      |> render_click("select_line_account:0", %{
        "id" => revenue_account.id,
        "name" => "4000 - Revenue"
      })

      view
      |> render_click("select_line_account:1", %{
        "id" => inventory_account.id,
        "name" => "1200 - Inventory"
      })

      # Fill in the rest of the form and submit
      html =
        render_validated_submit(view, %{
          "entry" => %{
            "entry_date" => Date.to_iso8601(Date.utc_today()),
            "entry_number" => "TEST-001",
            "memo" => "Test entry from form",
            "post_mode" => "draft"
          },
          "lines" => %{
            "0" => %{
              "account_id" => revenue_account.id,
              "debit_amount" => "100.00",
              "credit_amount" => "",
              "memo" => "Revenue"
            },
            "1" => %{
              "account_id" => inventory_account.id,
              "debit_amount" => "",
              "credit_amount" => "100.00",
              "memo" => "Inventory"
            }
          }
        })

      assert html =~ "saved as draft" or html =~ "TEST-001"

      # Verify entry was created
      {:ok, entries} = Ledger.list_journal_entries(tenant: tenant.id)
      assert Enum.any?(entries, &(&1.entry_number == "TEST-001"))
    end

    test "reconnect recovery preserves one exact manual root and stable line authority", %{
      conn: conn,
      tenant: tenant,
      revenue_account: revenue_account,
      inventory_account: inventory_account
    } do
      {:ok, first, _html} = live(conn, ~p"/ledger/entries/new")
      assert has_element?(first, ~s|#entry-form[phx-auto-recover="recover"]|)

      render_click(first, "select_line_account:0", %{"id" => revenue_account.id})
      render_click(first, "select_line_account:1", %{"id" => inventory_account.id})

      first
      |> form("#entry-form", %{
        "entry" => %{
          "entry_date" => Date.to_iso8601(Date.utc_today()),
          "entry_number" => "JE-LIVE-RECOVERY",
          "memo" => "Recovered manual journal",
          "post_mode" => "draft"
        },
        "lines" => %{
          "0" => %{
            "account_id" => revenue_account.id,
            "debit_amount" => "42.00",
            "credit_amount" => "",
            "memo" => "stable debit"
          },
          "1" => %{
            "account_id" => inventory_account.id,
            "debit_amount" => "",
            "credit_amount" => "42.00",
            "memo" => "stable credit"
          }
        }
      })
      |> render_change()

      accepted = socket_assigns(first)
      accepted_key = accepted.journal_entry_form_command.command_key
      accepted_refs = Enum.map(accepted.form_lines, & &1["line_ref"])
      params = recovery_params(accepted)

      for _attempt <- 1..2 do
        {:ok, recovered, _html} = live(conn, ~p"/ledger/entries/new")
        fresh_key = socket_assigns(recovered).journal_entry_form_command.command_key
        refute fresh_key == accepted_key

        render_hook(recovered, "recover", params)
        recovered_assigns = socket_assigns(recovered)

        assert recovered_assigns.journal_entry_form_command.command_key == accepted_key

        assert recovered_assigns.journal_entry_form_command.token ==
                 params["_journal_entry_form_command"]

        assert Enum.map(recovered_assigns.form_lines, & &1["line_ref"]) == accepted_refs

        assert Enum.map(recovered_assigns.form_lines, & &1["account_id"]) == [
                 revenue_account.id,
                 inventory_account.id
               ]

        render_submit(recovered, "save_entry", Map.put(params, "save_action", "save"))
      end

      {:ok, entries} = Ledger.list_journal_entries(tenant: tenant.id)
      assert [entry] = Enum.filter(entries, &(&1.entry_number == "JE-LIVE-RECOVERY"))

      Repo.with_tenant(tenant.id, fn ->
        lines =
          JournalEntryLine
          |> where([line], line.tenant_id == ^tenant.id and line.journal_entry_id == ^entry.id)
          |> order_by([line], asc: line.line_number)
          |> Repo.all()

        assert Enum.map(lines, & &1.source_line_id) == accepted_refs

        mutations =
          Repo.all(
            from(mutation in CanonicalMutation,
              where: mutation.tenant_id == ^tenant.id and mutation.document_id == ^entry.id
            )
          )

        versions =
          Repo.all(
            from(version in CanonicalVersion,
              where: version.tenant_id == ^tenant.id and version.document_id == ^entry.id
            )
          )

        assert [_root] = mutations
        assert [_version] = versions
        mutation_group_id = hd(mutations).mutation_group_id

        assert [_group] =
                 Repo.all(
                   from(group in LedgerMutationGroup,
                     where: group.tenant_id == ^tenant.id and group.id == ^mutation_group_id
                   )
                 )

        assert all_enqueued(worker: RunPoliciesWorker) == []

        assert Repo.all(
                 from(reversal in JournalEntry,
                   where:
                     reversal.tenant_id == ^tenant.id and reversal.reverses_entry_id == ^entry.id
                 )
               ) == []
      end)
    end

    test "recovery rejects forged authority and changed stable state without replacing fresh state",
         %{
           conn: conn,
           tenant: tenant,
           revenue_account: revenue_account,
           inventory_account: inventory_account
         } do
      {:ok, first, _html} = live(conn, ~p"/ledger/entries/new")
      render_click(first, "select_line_account:0", %{"id" => revenue_account.id})
      render_click(first, "select_line_account:1", %{"id" => inventory_account.id})

      first
      |> form("#entry-form", %{
        "entry" => %{
          "entry_date" => Date.to_iso8601(Date.utc_today()),
          "entry_number" => "JE-REJECT-RECOVERY",
          "memo" => "accepted state",
          "post_mode" => "draft"
        },
        "lines" => %{
          "0" => %{
            "account_id" => revenue_account.id,
            "debit_amount" => "12.00",
            "credit_amount" => "",
            "memo" => "debit"
          },
          "1" => %{
            "account_id" => inventory_account.id,
            "debit_amount" => "",
            "credit_amount" => "12.00",
            "memo" => "credit"
          }
        }
      })
      |> render_change()

      accepted = socket_assigns(first)
      accepted_params = recovery_params(accepted)
      accepted_token = accepted_params["_journal_entry_form_command"]
      salt = Backfill.TokenSalts.salt!(:journal_entry_form_command)

      assert {:ok, claims} =
               Phoenix.Token.verify(BackfillWeb.Endpoint, salt, accepted_token, max_age: 86_400)

      changed_line_params =
        put_in(
          accepted_params,
          ["lines", "0", "line_ref"],
          Ecto.UUID.generate()
        )

      changed_account_params =
        put_in(
          accepted_params,
          ["lines", "0", "account_id"],
          inventory_account.id
        )

      invalid_recoveries = [
        {accepted_token <> "tampered", accepted_params},
        {Phoenix.Token.sign(BackfillWeb.Endpoint, salt, claims,
           signed_at: System.system_time(:second) - 86_401
         ), accepted_params},
        {Phoenix.Token.sign(
           BackfillWeb.Endpoint,
           salt,
           Map.put(claims, "tenant_id", Ecto.UUID.generate())
         ), accepted_params},
        {Phoenix.Token.sign(
           BackfillWeb.Endpoint,
           salt,
           Map.put(claims, "action", "update_draft")
         ), accepted_params},
        {Phoenix.Token.sign(
           BackfillWeb.Endpoint,
           salt,
           Map.put(claims, "target_document_id", Ecto.UUID.generate())
         ), accepted_params},
        {accepted_token, changed_line_params},
        {accepted_token, changed_account_params}
      ]

      for {token, submitted_params} <- invalid_recoveries do
        {:ok, recovered, _html} = live(conn, ~p"/ledger/entries/new")
        fresh = socket_assigns(recovered)

        html =
          render_hook(
            recovered,
            "recover",
            Map.put(submitted_params, "_journal_entry_form_command", token)
          )

        rejected = socket_assigns(recovered)
        assert html =~ "Journal entry form session could not be recovered"
        assert rejected.journal_entry_form_command == fresh.journal_entry_form_command
        assert rejected.form_data == fresh.form_data
        assert rejected.form_lines == fresh.form_lines
      end

      {:ok, entries} = Ledger.list_journal_entries(tenant: tenant.id)
      refute Enum.any?(entries, &(&1.entry_number == "JE-REJECT-RECOVERY"))
    end

    test "a recovered token rejects direct save payload substitution without writes", %{
      conn: conn,
      tenant: tenant,
      revenue_account: revenue_account,
      inventory_account: inventory_account
    } do
      {:ok, first, _html} = live(conn, ~p"/ledger/entries/new")
      render_click(first, "select_line_account:0", %{"id" => revenue_account.id})
      render_click(first, "select_line_account:1", %{"id" => inventory_account.id})

      first
      |> form("#entry-form", %{
        "entry" => %{
          "entry_date" => Date.to_iso8601(Date.utc_today()),
          "entry_number" => "JE-DIRECT-SUBSTITUTION",
          "memo" => "accepted memo",
          "post_mode" => "draft"
        },
        "lines" => %{
          "0" => %{
            "account_id" => revenue_account.id,
            "debit_amount" => "30.00",
            "credit_amount" => "",
            "memo" => "debit"
          },
          "1" => %{
            "account_id" => inventory_account.id,
            "debit_amount" => "",
            "credit_amount" => "30.00",
            "memo" => "credit"
          }
        }
      })
      |> render_change()

      accepted_params = first |> socket_assigns() |> recovery_params()
      accepted_lines = accepted_params["lines"]

      forged_submissions = [
        put_in(accepted_params, ["entry", "memo"], "forged memo"),
        put_in(accepted_params, ["lines", "0", "account_id"], inventory_account.id),
        accepted_params
        |> put_in(["lines", "0", "debit_amount"], "31.00")
        |> put_in(["lines", "1", "credit_amount"], "31.00"),
        accepted_params
        |> put_in(["lines", "0"], accepted_lines["1"])
        |> put_in(["lines", "1"], accepted_lines["0"])
      ]

      counts = manual_persistence_counts(tenant.id)

      for submitted <- forged_submissions do
        {:ok, recovered, _html} = live(conn, ~p"/ledger/entries/new")
        render_hook(recovered, "recover", accepted_params)
        recovered_state = socket_assigns(recovered)

        html =
          render_submit(
            recovered,
            "save_entry",
            Map.put(submitted, "save_action", "save")
          )

        assert html =~ "Journal command expired"

        assert socket_assigns(recovered).journal_entry_form_command ==
                 recovered_state.journal_entry_form_command

        assert socket_assigns(recovered).form_data == recovered_state.form_data
        assert socket_assigns(recovered).form_lines == recovered_state.form_lines
        assert manual_persistence_counts(tenant.id) == counts
      end
    end

    test "save handler creates entries for accounts without account codes", %{
      conn: conn,
      tenant: tenant
    } do
      uniq = System.unique_integer([:positive])

      debit_account =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "csv_upload",
            source_id: "no-code-debit-#{uniq}",
            active: true,
            code: nil,
            name: "No Code Debit #{uniq}",
            type: "asset"
          },
          tenant: tenant.id
        )

      credit_account =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "csv_upload",
            source_id: "no-code-credit-#{uniq}",
            active: true,
            code: nil,
            name: "No Code Credit #{uniq}",
            type: "revenue"
          },
          tenant: tenant.id
        )

      socket = %Phoenix.LiveView.Socket{
        endpoint: BackfillWeb.Endpoint,
        router: BackfillWeb.Router,
        view: BackfillWeb.LedgerExplorerLive,
        assigns: %{
          tenant: tenant,
          accounts: [debit_account, credit_account],
          entry_params: %{},
          form_lines: [],
          editing_entry: nil,
          actor: conn.assigns.actor,
          flash: %{},
          __changed__: %{}
        }
      }

      socket = EntryForm.init_new_entry(socket)

      {:noreply, socket} =
        EntryForm.handle_select_line_account("0", %{"id" => debit_account.id}, socket)

      {:noreply, socket} =
        EntryForm.handle_select_line_account("1", %{"id" => credit_account.id}, socket)

      entry_params = %{
        "entry_date" => Date.to_iso8601(Date.utc_today()),
        "entry_number" => "NOCODE-#{uniq}",
        "memo" => "No-code account entry",
        "post_mode" => "draft"
      }

      line_params = %{
        "0" => %{
          "account_id" => debit_account.id,
          "debit_amount" => "25.00",
          "credit_amount" => "",
          "memo" => ""
        },
        "1" => %{
          "account_id" => credit_account.id,
          "debit_amount" => "",
          "credit_amount" => "25.00",
          "memo" => ""
        }
      }

      {:noreply, socket} =
        EntryForm.handle_validate_form(
          %{"entry" => entry_params, "lines" => line_params},
          socket
        )

      params =
        socket.assigns
        |> recovery_params()
        |> Map.put("save_action", "save")

      assert {:noreply, _updated_socket} =
               EntryForm.handle_save_entry(params, socket)

      {:ok, entries} = Ledger.list_journal_entries(tenant: tenant.id)
      entry = Enum.find(entries, &(&1.entry_number == "NOCODE-#{uniq}"))
      entry = Ash.load!(entry, [:lines], tenant: tenant.id)

      assert Enum.map(entry.lines, & &1.account_id) |> Enum.sort() ==
               Enum.sort([debit_account.id, credit_account.id])

      assert Enum.all?(entry.lines, &is_nil(&1.account_code))
    end

    test "an already-open journal form reflects a newly hard-blocked period", %{
      conn: conn,
      tenant: tenant,
      revenue_account: revenue_account,
      inventory_account: inventory_account
    } do
      {:ok, view, _html} = live(conn, ~p"/ledger/entries/new")

      {:ok, _tenant} =
        Tenants.set_closing_date(tenant, %{
          books_closed_through: ~D[2026-05-31],
          closing_date_enforcement: :hard_block
        })

      view
      |> render_click("select_line_account:0", %{
        "id" => revenue_account.id,
        "name" => "4000 - Revenue"
      })

      view
      |> render_click("select_line_account:1", %{
        "id" => inventory_account.id,
        "name" => "1200 - Inventory"
      })

      html =
        render_validated_submit(view, %{
          "entry" => %{
            "entry_date" => "2026-05-30",
            "entry_number" => "CLOSED-HARD-BLOCK",
            "memo" => "Closed period test",
            "post_mode" => "draft"
          },
          "lines" => %{
            "0" => %{
              "account_id" => revenue_account.id,
              "debit_amount" => "100.00",
              "credit_amount" => "",
              "memo" => "Debit"
            },
            "1" => %{
              "account_id" => inventory_account.id,
              "debit_amount" => "",
              "credit_amount" => "100.00",
              "memo" => "Credit"
            }
          }
        })

      assert html =~ "Closed Period"
      assert html =~ "Hard block is enabled"
      refute has_element?(view, "form[phx-submit=unlock_period_entry]")
      assert html =~ ~s(id="entry-form")
      assert html =~ "CLOSED-HARD-BLOCK"
      assert html =~ "Closed period test"
      assert html =~ "Debit"
      assert html =~ "Credit"

      {:ok, entries} = Ledger.list_journal_entries(tenant: tenant.id)
      refute Enum.any?(entries, &(&1.entry_number == "CLOSED-HARD-BLOCK"))
    end

    test "shows balance indicator", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/ledger/entries/new")

      # Initially should show balanced (both 0)
      assert html =~ "Balanced"
    end

    test "can cancel new entry form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ledger/entries/new")

      assert {:error, {:live_redirect, %{to: "/ledger"}}} =
               view
               |> element("a", "Cancel")
               |> render_click()
    end
  end

  describe "edit journal entry" do
    test "opens edit form for draft entry", %{conn: conn, tenant: tenant} do
      entry = create_journal_entry(tenant.id, %{status: "draft"})

      DataCase.with_rls_role(fn ->
        Repo.clear_tenant()
        {:ok, view, _html} = live(conn, ~p"/ledger/entries/#{entry.id}/edit")
        assert has_element?(view, "#entry-form")
        assert socket_assigns(view).editing_entry.id == entry.id
      end)
    end

    test "updates draft entry with new amounts", %{conn: conn, tenant: tenant} do
      entry = create_journal_entry(tenant.id, %{status: "draft", memo: "Original memo"})

      {:ok, view, _html} = live(conn, ~p"/ledger/entries/#{entry.id}/edit")

      # Accounts should already be selected from the entry, just update amounts
      html =
        render_validated_submit(view, %{
          "entry" => %{
            "entry_date" => Date.to_iso8601(entry.entry_date),
            "entry_number" => entry.entry_number,
            "memo" => "Updated memo",
            "post_mode" => "draft"
          },
          "lines" => %{
            "0" => %{
              "debit_amount" => "200.00",
              "credit_amount" => "",
              "memo" => ""
            },
            "1" => %{
              "debit_amount" => "",
              "credit_amount" => "200.00",
              "memo" => ""
            }
          }
        })

      assert html =~ "saved" or html =~ "Updated memo"

      # Verify entry was updated
      {:ok, updated} = Ledger.read_one_journal_entry(entry.id, tenant: tenant.id)
      assert updated.memo == "Updated memo"
    end

    test "recovery rejects a concurrent draft head without overwriting it", %{
      conn: conn,
      tenant: tenant
    } do
      entry = create_journal_entry(tenant.id, %{status: "draft", memo: "Disconnected memo"})
      {:ok, first, _html} = live(conn, ~p"/ledger/entries/#{entry.id}/edit")
      initial = socket_assigns(first)

      first
      |> form("#entry-form", %{
        "entry" => initial.form_data,
        "lines" =>
          initial.form_lines
          |> Enum.with_index()
          |> Map.new(fn {line, index} ->
            {to_string(index),
             %{
               "account_id" => line["account_id"],
               "debit_amount" => line["debit_amount"],
               "credit_amount" => line["credit_amount"],
               "memo" => line["memo"]
             }}
          end)
      })
      |> render_change()

      stale_params = first |> socket_assigns() |> recovery_params()
      current = Ash.load!(entry, :lines, tenant: tenant.id, actor: conn.assigns.actor)

      concurrent_payload = %{
        "entry_date" => Date.to_iso8601(entry.entry_date),
        "entry_number" => entry.entry_number,
        "memo" => "Concurrent authenticated memo",
        "source_id" => entry.source_id,
        "source_system" => entry.source_system,
        "lines" =>
          current.lines
          |> Enum.sort_by(& &1.line_number)
          |> Enum.map(fn line ->
            %{
              "line_ref" => line.source_line_id,
              "account_id" => line.account_id,
              "debit_amount" => line.debit_amount && "175.00",
              "credit_amount" => line.credit_amount && "175.00",
              "description" => line.memo
            }
          end)
      }

      assert {:ok, concurrently_updated} =
               JournalEntryWorkflow.update_draft(entry, concurrent_payload,
                 tenant: tenant.id,
                 actor: conn.assigns.actor,
                 actor_provenance: [
                   surface: :ui,
                   action: :update_draft,
                   idempotency_key: Ecto.UUID.generate(),
                   target_document_id: entry.id
                 ]
               )

      assert concurrently_updated.memo == "Concurrent authenticated memo"
      counts = manual_persistence_counts(tenant.id)

      {:ok, recovered, _html} = live(conn, ~p"/ledger/entries/#{entry.id}/edit")
      fresh = socket_assigns(recovered)
      html = render_hook(recovered, "recover", stale_params)
      rejected = socket_assigns(recovered)

      assert html =~ "Journal entry form session could not be recovered"
      assert rejected.journal_entry_form_command == fresh.journal_entry_form_command
      assert rejected.form_data == fresh.form_data
      assert rejected.form_lines == fresh.form_lines

      html =
        render_submit(
          recovered,
          "save_entry",
          Map.put(stale_params, "save_action", "save")
        )

      assert html =~ "Journal command expired"
      assert manual_persistence_counts(tenant.id) == counts

      {:ok, preserved} =
        Ledger.read_one_journal_entry(entry.id, tenant: tenant.id, load: [:lines])

      assert preserved.memo == "Concurrent authenticated memo"

      assert Enum.map(Enum.sort_by(preserved.lines, & &1.line_number), fn line ->
               line.debit_amount || line.credit_amount
             end) == [Decimal.new("175.00"), Decimal.new("175.00")]
    end

    test "cannot edit posted entry", %{conn: conn, tenant: tenant} do
      entry = create_journal_entry(tenant.id, %{status: "posted"})

      # Should redirect with error flash
      assert {:error,
              {:live_redirect, %{to: _, flash: %{"error" => "Only draft entries can be edited"}}}} =
               live(conn, ~p"/ledger/entries/#{entry.id}/edit")
    end
  end

  describe "duplicate journal entry" do
    test "opens duplicate form with entry data", %{conn: conn, tenant: tenant} do
      entry = create_journal_entry(tenant.id, %{memo: "Original entry"})

      {:ok, _view, html} = live(conn, ~p"/ledger/entries/#{entry.id}/duplicate")

      assert html =~ "Duplicate Journal Entry"
      assert html =~ "Original entry"
      # Should have today's date, not original entry date
      assert html =~ Date.to_iso8601(Date.utc_today())
    end

    test "creates new entry from duplicate", %{
      conn: conn,
      tenant: tenant,
      revenue_account: revenue_account,
      inventory_account: inventory_account
    } do
      entry = create_journal_entry(tenant.id, %{memo: "Original entry"})

      {:ok, view, _html} = live(conn, ~p"/ledger/entries/#{entry.id}/duplicate")

      # Accounts should already be populated from the duplicated entry
      render_validated_submit(view, %{
        "entry" => %{
          "entry_date" => Date.to_iso8601(Date.utc_today()),
          "entry_number" => "DUP-001",
          "memo" => "Duplicated entry",
          "post_mode" => "draft"
        },
        "lines" => %{
          "0" => %{
            "account_id" => revenue_account.id,
            "debit_amount" => "100.00",
            "credit_amount" => "",
            "memo" => ""
          },
          "1" => %{
            "account_id" => inventory_account.id,
            "debit_amount" => "",
            "credit_amount" => "100.00",
            "memo" => ""
          }
        }
      })

      # Verify new entry was created (original still exists)
      {:ok, entries} = Ledger.list_journal_entries(tenant: tenant.id)
      assert Enum.any?(entries, &(&1.entry_number == "DUP-001"))
      assert Enum.any?(entries, &(&1.id == entry.id))
    end
  end

  describe "add/remove lines" do
    test "can add a new line", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/ledger/entries/new")

      # Count initial lines (should be 2) - look for line memo inputs
      initial_count = count_occurrences(html, "lines[")
      assert initial_count > 0

      html =
        view
        |> element("button[phx-click=\"add_line\"]")
        |> render_click()

      # Should have more line inputs now
      new_count = count_occurrences(html, "lines[")
      assert new_count > initial_count
    end

    test "can remove a line when more than 2 exist", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ledger/entries/new")

      # Add a line first
      html =
        view
        |> element("button[phx-click=\"add_line\"]")
        |> render_click()

      count_after_add = count_occurrences(html, "lines[")

      # Now remove one
      html =
        view
        |> element("button[phx-click=\"remove_line\"][phx-value-index=\"2\"]")
        |> render_click()

      count_after_remove = count_occurrences(html, "lines[")
      assert count_after_remove < count_after_add
    end
  end

  # Helper functions

  defp closed_period_dialog(view) do
    view |> element("template#closed-period-portal[data-phx-portal=body]") |> render()
  end

  defp count_occurrences(html, pattern) do
    html
    |> String.split(pattern)
    |> length()
    |> Kernel.-(1)
  end

  defp create_journal_entry(tenant_id, attrs \\ %{}) do
    {:ok, accounts} = Ledger.list_canonical_accounts(tenant: tenant_id)
    revenue = Enum.find(accounts, &(&1.code == "4000"))
    inventory = Enum.find(accounts, &(&1.code == "1200"))
    source_id = "ledger-test-#{Ecto.UUID.generate()}"

    default_attrs = %{
      tenant_id: tenant_id,
      source_id: source_id,
      source_system: "ledger_test",
      entry_date: Date.utc_today(),
      entry_number: "JE-#{:erlang.unique_integer([:positive])}",
      status: "posted",
      memo: "Test journal entry",
      lineage_kind: :manual_workflow,
      lineage_key: "ledger_test:#{source_id}"
    }

    merged_attrs = Map.merge(default_attrs, attrs)

    lines = [
      %{
        tenant_id: tenant_id,
        line_number: 1,
        source_line_id: "ledger-test-line:#{Ecto.UUID.generate()}",
        account_id: revenue.id,
        account_code: revenue.code,
        debit_amount: Decimal.new("100.00"),
        memo: "Debit line"
      },
      %{
        tenant_id: tenant_id,
        line_number: 2,
        source_line_id: "ledger-test-line:#{Ecto.UUID.generate()}",
        account_id: inventory.id,
        account_code: inventory.code,
        credit_amount: Decimal.new("100.00"),
        memo: "Credit line"
      }
    ]

    JournalEntry
    |> Ash.Changeset.for_create(:create, Map.put(merged_attrs, :lines, lines))
    |> Ash.create!(tenant: tenant_id, load: [:lines])
  end

  defp create_unbalanced_entry(tenant_id) do
    {:ok, accounts} = Ledger.list_canonical_accounts(tenant: tenant_id)
    revenue = Enum.find(accounts, &(&1.code == "4000"))
    inventory = Enum.find(accounts, &(&1.code == "1200"))
    source_id = "ledger-unbalanced-#{Ecto.UUID.generate()}"

    attrs = %{
      tenant_id: tenant_id,
      source_id: source_id,
      source_system: "ledger_test",
      entry_date: Date.utc_today(),
      entry_number: "JE-UNBAL-#{:erlang.unique_integer([:positive])}",
      status: "draft",
      memo: "Unbalanced entry",
      lineage_kind: :manual_workflow,
      lineage_key: "ledger_test:#{source_id}"
    }

    lines = [
      %{
        tenant_id: tenant_id,
        line_number: 1,
        source_line_id: "ledger-unbalanced-line:#{Ecto.UUID.generate()}",
        account_id: revenue.id,
        account_code: revenue.code,
        debit_amount: Decimal.new("100.00")
      },
      %{
        tenant_id: tenant_id,
        line_number: 2,
        source_line_id: "ledger-unbalanced-line:#{Ecto.UUID.generate()}",
        account_id: inventory.id,
        account_code: inventory.code,
        credit_amount: Decimal.new("50.00")
      }
    ]

    JournalEntry
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :lines, lines))
    |> Ash.create!(tenant: tenant_id, load: [:lines])
  end

  defp create_test_accounts(tenant_id) do
    accounts = [
      %{code: "1200", name: "Inventory", type: "asset"},
      %{code: "4000", name: "Revenue", type: "revenue"}
    ]

    created =
      Enum.map(accounts, fn attrs ->
        Ledger.create_canonical_account!(
          Map.merge(attrs, %{
            tenant_id: tenant_id,
            source_system: "test",
            source_id: attrs.code,
            active: true
          }),
          tenant: tenant_id
        )
      end)

    created
  end

  describe "tab switching" do
    test "can switch to trial balance view", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ledger")

      html =
        view
        |> element("button[phx-click=\"view_change\"][phx-value-view=\"trial_balance\"]")
        |> render_click()

      assert_patch(view, ~p"/ledger/trial-balance")
      assert html =~ "Trial Balance"
    end

    test "can switch back to entries view", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ledger/trial-balance")

      html =
        view
        |> element("button[phx-click=\"view_change\"][phx-value-view=\"entries\"]")
        |> render_click()

      assert_patch(view, ~p"/ledger")
      assert html =~ "Ledger Explorer"
      assert html =~ "Export"
    end

    test "loads trial balance view from URL", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/ledger/trial-balance")

      assert html =~ "Trial Balance"
    end
  end

  describe "post entry" do
    test "can post a draft entry from detail view", %{conn: conn, tenant: tenant} do
      entry = create_journal_entry(tenant.id, %{status: "draft", memo: "Draft to post"})

      {:ok, view, html} = live(conn, ~p"/ledger/entries/#{entry.id}")

      # Should show post button for draft entry
      assert html =~ "Post Entry" or html =~ "phx-click=\"post_entry\""

      # Post the entry
      html =
        view
        |> element("button[phx-click=\"post_entry\"]")
        |> render_click()

      # Should show success or the entry should now be posted
      assert html =~ "posted" or html =~ "Posted"

      # Verify entry status changed
      {:ok, updated} = Ledger.read_one_journal_entry(entry.id, tenant: tenant.id)
      assert updated.status == :posted
    end

    test "a draft opened before a hard close offers no override and stays unposted", %{
      conn: conn,
      tenant: tenant
    } do
      entry = create_journal_entry(tenant.id, %{status: "draft"})
      {:ok, view, _html} = live(conn, ~p"/ledger/entries/#{entry.id}")

      {:ok, _} =
        Tenants.set_closing_date(tenant, %{
          books_closed_through: entry.entry_date,
          closing_date_enforcement: :hard_block
        })

      view |> element("button[phx-click=post_entry]") |> render_click()
      dialog = closed_period_dialog(view)
      assert dialog =~ ~s(role="dialog")
      assert dialog =~ "Hard block is enabled"
      assert dialog =~ ~s(phx-click="close_period_unlock_modal")
      assert dialog =~ ~s(phx-key="Escape")
      refute dialog =~ ~s(phx-submit="unlock_period_entry")
      assert Ledger.read_one_journal_entry!(entry.id, tenant: tenant.id).status == :draft
    end

    test "password retries honor the current closing policy from another tab", %{
      conn: conn,
      tenant: tenant
    } do
      entry = create_journal_entry(tenant.id, %{status: "draft"})

      {:ok, tenant} =
        Tenants.set_closing_date(tenant, %{
          books_closed_through: entry.entry_date,
          closing_date_enforcement: :hard_block
        })

      {:ok, view, _html} = live(conn, ~p"/ledger/entries/#{entry.id}")
      {:ok, tenant} = Tenants.set_closing_date_password(tenant, "test-close")
      {:ok, tenant} = Tenants.set_closing_date(tenant, %{closing_date_enforcement: :password})

      view |> element("button[phx-click=post_entry]") |> render_click()
      assert closed_period_dialog(view) =~ ~s(phx-submit="unlock_period_entry")

      render_submit(view, "unlock_period_entry", %{
        period_unlock: %{password: "test-close", review_token: Ecto.UUID.generate()}
      })

      assert has_element?(view, "#flash-error", "Review the current entry")
      assert Ledger.read_one_journal_entry!(entry.id, tenant: tenant.id).status == :draft

      {:ok, tenant} = Tenants.set_closing_date(tenant, %{closing_date_enforcement: :hard_block})
      render_submit(view, "unlock_period_entry", %{period_unlock: %{password: "test-close"}})
      assert closed_period_dialog(view) =~ "Hard block is enabled"
      refute closed_period_dialog(view) =~ ~s(phx-submit="unlock_period_entry")
      assert Ledger.read_one_journal_entry!(entry.id, tenant: tenant.id).status == :draft

      render_click(view, "close_period_unlock_modal")
      refute has_element?(view, "#closed-period-portal")
      {:ok, _} = Tenants.set_closing_date(tenant, %{closing_date_enforcement: :password})
      view |> element("button[phx-click=post_entry]") |> render_click()
      render_submit(view, "unlock_period_entry", %{period_unlock: %{password: "wrong"}})
      assert has_element?(view, "#flash-error", "Invalid closing-date password")
      assert Ledger.read_one_journal_entry!(entry.id, tenant: tenant.id).status == :draft

      render_submit(view, "unlock_period_entry", %{period_unlock: %{password: "test-close"}})
      refute has_element?(view, "#closed-period-portal")
      assert Ledger.read_one_journal_entry!(entry.id, tenant: tenant.id).status == :posted
    end

    test "post button not shown for already posted entries", %{conn: conn, tenant: tenant} do
      entry = create_journal_entry(tenant.id, %{status: "posted"})

      {:ok, _view, html} = live(conn, ~p"/ledger/entries/#{entry.id}")

      # Should not show post button for posted entry
      refute html =~ "phx-click=\"post_entry\""
    end

    test "reverse is one authenticated command with reciprocal derived effects", %{
      conn: conn,
      tenant: tenant
    } do
      entry = create_journal_entry(tenant.id, %{status: "posted"})

      {:ok, view, html} = live(conn, ~p"/ledger/entries/#{entry.id}")
      assert html =~ "phx-click=\"reverse_entry\""

      html =
        view
        |> element("button[phx-click=\"reverse_entry\"]")
        |> render_click()

      assert html =~ "reversed successfully"

      {:ok, original} = Ledger.read_one_journal_entry(entry.id, tenant: tenant.id)
      assert original.status == :reversed

      {:ok, entries} = Ledger.list_journal_entries(tenant: tenant.id)
      reversal = Enum.find(entries, &(&1.reverses_entry_id == entry.id))
      assert reversal
      assert original.metadata["manual_reversal"]["reversal_entry_id"] == reversal.id
    end
  end

  describe "trial balance view" do
    setup %{tenant: tenant} do
      # Create some posted entries for trial balance
      create_journal_entry(tenant.id, %{
        status: "posted",
        memo: "TB Entry 1",
        entry_date: ~D[2025-01-15]
      })

      create_journal_entry(tenant.id, %{
        status: "posted",
        memo: "TB Entry 2",
        entry_date: ~D[2025-01-20]
      })

      :ok
    end

    test "renders trial balance page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/ledger/trial-balance")

      assert html =~ "Trial Balance"
      # Should show as-of date selector
      assert html =~ "As of date"
    end

    test "can select as-of date", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ledger/trial-balance")

      # Change the as-of date using the trial_balance_change event
      html =
        view
        |> form("form[phx-change=\"trial_balance_change\"]", %{"as_of" => "2025-01-31"})
        |> render_change()

      # Should show trial balance data
      assert html =~ "Trial Balance"
    end

    test "highlights the account shown in Account Activity", %{
      conn: conn,
      revenue_account: revenue,
      inventory_account: inventory
    } do
      {:ok, view, _html} = live(conn, ~p"/ledger/trial-balance")
      selected_row = "#trial-balance-accounts tr[class~='bg-primary/10']"
      refute has_element?(view, selected_row)

      for account <- [revenue, inventory] do
        view
        |> element("tr[phx-value-account_id='#{account.id}']")
        |> render_click()

        assert has_element?(view, selected_row, account.name)
        assert has_element?(view, "#trial-balance-activity p", account.name)
      end

      refute has_element?(view, selected_row, revenue.name)
      view |> element("button[phx-click='trial_balance_clear_account']") |> render_click()
      refute has_element?(view, selected_row)
    end

    test "account activity opens the numbered invoice directly and through its journal entry", %{
      conn: conn,
      tenant: tenant,
      revenue_account: account
    } do
      invoice =
        FinanceFixtures.create_canonical_invoice!(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "invoice-ledger-link",
            document_type: "finance.invoice",
            document_number: "WL-1020",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            document_date: ~D[2025-01-21]
          },
          tenant: tenant.id
        )

      {:ok, version} = Versioning.create_version(invoice, "finance.invoice", tenant.id)

      entry =
        create_journal_entry(tenant.id, %{
          canonical_document_version_id: version.id,
          entry_date: ~D[2025-01-21]
        })

      activity_path = ~p"/ledger/trial-balance/#{account.id}"
      invoice_path = ~p"/invoices/#{invoice.id}"
      entry_path = ~p"/ledger/entries/#{entry.id}"

      {:ok, view, _html} = live(conn, activity_path)

      view
      |> element("td > a + a[href='#{entry_path}']", "Journal entry #{entry.entry_number}")
      |> render_click()

      assert_patch(view, entry_path)
      assert has_element?(view, "h3", "Journal Lines")
      assert has_element?(view, "a[href='#{invoice_path}']", "Invoice WL-1020")

      render_patch(view, activity_path)

      assert {:error, {:live_redirect, %{to: ^invoice_path}}} =
               view
               |> element("td > a:first-child[href='#{invoice_path}']", "Invoice WL-1020")
               |> render_click()
    end

    test "manual account activity opens the journal entry as its primary link", %{
      conn: conn,
      tenant: tenant,
      revenue_account: account
    } do
      entry = create_journal_entry(tenant.id, %{entry_number: "JE-MANUAL"})
      entry_path = ~p"/ledger/entries/#{entry.id}"

      {:ok, view, _html} =
        live(conn, ~p"/ledger/trial-balance/#{account.id}")

      view
      |> element("td > a:only-of-type[href='#{entry_path}']", "Journal entry JE-MANUAL")
      |> render_click()

      assert_patch(view, entry_path)
      assert has_element?(view, "h3", "Journal Lines")
      refute has_element?(view, "a", "Source document")
    end
  end

  describe "dimension filtering" do
    test "dimension filtering uses filter_change event", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ledger")

      # Dimension filtering is handled through the standard filter_change event
      html = render(view)
      assert html =~ "Ledger Explorer"
    end
  end

  describe "account line search" do
    test "renders searchable account select for each line", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/ledger/entries/new")

      # Verify the SearchableSelect component is rendered for line accounts
      # The component handles its own filtering internally
      assert html =~ "line-account-0"
      assert html =~ "line-account-1"
      assert html =~ "Account..."
    end
  end

  defp recovery_params(assigns) do
    %{
      "_journal_entry_form_command" => assigns.journal_entry_form_command.token,
      "entry" => assigns.form_data,
      "lines" =>
        assigns.form_lines
        |> Enum.with_index()
        |> Map.new(fn {line, index} ->
          {to_string(index),
           %{
             "line_ref" => line["line_ref"],
             "account_id" => line["account_id"],
             "debit_amount" => line["debit_amount"],
             "credit_amount" => line["credit_amount"],
             "memo" => line["memo"],
             "_dimensions" => Jason.encode!(line["dimensions"] || %{})
           }}
        end)
    }
  end

  defp render_validated_submit(view, params) do
    view
    |> form("#entry-form", params)
    |> render_change()

    view
    |> form("#entry-form", params)
    |> render_submit()
  end

  defp manual_persistence_counts(tenant_id) do
    Repo.with_tenant(tenant_id, fn ->
      %{
        entries:
          Repo.aggregate(
            from(entry in JournalEntry, where: entry.tenant_id == ^tenant_id),
            :count,
            :id
          ),
        groups:
          Repo.aggregate(
            from(group in LedgerMutationGroup, where: group.tenant_id == ^tenant_id),
            :count,
            :id
          ),
        jobs: Repo.aggregate(Oban.Job, :count, :id),
        lines:
          Repo.aggregate(
            from(line in JournalEntryLine, where: line.tenant_id == ^tenant_id),
            :count,
            :id
          ),
        mutations:
          Repo.aggregate(
            from(mutation in CanonicalMutation, where: mutation.tenant_id == ^tenant_id),
            :count,
            :id
          ),
        versions:
          Repo.aggregate(
            from(version in CanonicalVersion, where: version.tenant_id == ^tenant_id),
            :count,
            :id
          )
      }
    end)
  end

  defp socket_assigns(view), do: :sys.get_state(view.pid).socket.assigns
end
