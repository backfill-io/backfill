# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLiveTest do
  @moduledoc """
  LiveView tests for the Inbox page — mount, filtering, task actions, and navigation.
  """
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Inbox

  setup :register_and_log_in_user

  defp create_task!(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      task_type: :import_error,
      title: "Test task #{System.unique_integer([:positive])}",
      description: "A test task"
    }

    {:ok, task} = Inbox.create_task(Map.merge(defaults, attrs), tenant: tenant.id)
    task
  end

  describe "mount" do
    test "renders inbox page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/inbox")
      assert html =~ "Finance Inbox"
    end

    test "renders with empty task list", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/inbox")
      # Page should render without error even with no tasks
      assert html =~ "Finance Inbox"
    end
  end

  describe "task rendering" do
    test "displays inbox tasks", %{conn: conn, tenant: tenant} do
      create_task!(tenant, %{title: "Review invoice import error"})

      {:ok, _view, html} = live(conn, ~p"/inbox")
      assert html =~ "Review invoice import error"
    end

    test "a bank amount change links to the posted transaction for review", %{
      conn: conn,
      tenant: tenant
    } do
      account_id = Ecto.UUID.generate()
      transaction_id = Ecto.UUID.generate()

      task =
        create_task!(tenant, %{
          task_type: :bank_amount_change,
          source_type: "stripe_bank_transaction_amount",
          source_id: transaction_id,
          title: "Bank amount changed after posting",
          description: "The posted amount was -12.50 USD. The bank now reports -15.00 USD.",
          metadata: %{
            "bank_account_id" => account_id,
            "posted_amount" => "-12.50",
            "posted_currency" => "USD",
            "feed_amount" => "-15.00",
            "feed_currency" => "USD"
          }
        })

      {:ok, view, _html} = live(conn, ~p"/inbox/#{task.id}?type=transactions")
      assert has_element?(view, "#inbox-table-row-#{task.id} .sr-only", "Bank feed alert")
      assert has_element?(view, "#inbox-bank-amount-change", task.description)

      assert has_element?(
               view,
               "#inbox-bank-amount-change",
               "leaves the posted transaction unchanged"
             )

      path = ~p"/banking/#{account_id}/transactions/#{transaction_id}?status=posted"

      assert has_element?(
               view,
               "#inbox-bank-amount-change a[href='#{path}']",
               "Review posted transaction"
             )

      assert has_element?(view, "#inbox-detail-pane button[phx-click=dismiss]")
      refute has_element?(view, "#inbox-detail-pane button[phx-click=retry_import]")

      Inbox.update_task!(
        task,
        %{description: "Stripe now reports -16.00 USD."},
        tenant: tenant.id,
        actor: conn.assigns.actor,
        authorize?: true
      )

      Phoenix.PubSub.broadcast(
        Backfill.PubSub,
        "inbox:#{tenant.id}",
        {:inbox_updated, :bank_amount_change}
      )

      assert has_element?(view, "#inbox-bank-amount-change", "-16.00 USD")

      render_click(view, "toggle_select", %{"id" => task.id})
      assert has_element?(view, "button[phx-click=bulk_resolve]")
      refute has_element?(view, "button[phx-click=bulk_retry]")

      view |> element("#inbox-detail-pane button[phx-click=resolve]") |> render_click()
      assert Inbox.get_task!(task.id, tenant: tenant.id).status == :resolved
    end

    test "bank feed alerts open the pending or reconciled transaction in its register", %{
      conn: conn,
      tenant: tenant
    } do
      account_id = Ecto.UUID.generate()

      for {status, feed_status, title} <- [
            {"pending", "posted", "Bank amount changed after unposting"},
            {"reconciled", "void", "Bank transaction voided after reconciliation"}
          ] do
        task =
          create_task!(tenant, %{
            task_type: :bank_amount_change,
            source_type: "stripe_bank_transaction_amount",
            source_id: Ecto.UUID.generate(),
            title: title,
            metadata: %{
              "bank_account_id" => account_id,
              "transaction_status" => status,
              "feed_status" => feed_status
            }
          })

        {:ok, view, _html} = live(conn, ~p"/inbox/#{task.id}?type=transactions")
        assert has_element?(view, "#inbox-table-row-#{task.id}", title)

        assert has_element?(
                 view,
                 "#inbox-bank-amount-change",
                 "leaves the #{status} transaction unchanged"
               )

        path = ~p"/banking/#{account_id}/transactions/#{task.source_id}?status=#{status}"

        assert has_element?(
                 view,
                 "#inbox-bank-amount-change a[href='#{path}']",
                 "Review #{status} transaction"
               )
      end
    end

    test "displays multiple task types", %{conn: conn, tenant: tenant} do
      create_task!(tenant, %{
        task_type: :import_error,
        title: "Failed invoice import"
      })

      create_task!(tenant, %{
        task_type: :policy_failure,
        title: "Journal entry creation failed"
      })

      {:ok, _view, html} = live(conn, ~p"/inbox")
      assert html =~ "Failed invoice import"
      assert html =~ "Journal entry creation failed"
    end
  end

  describe "handle_params / type filtering" do
    test "filters by errors type", %{conn: conn, tenant: tenant} do
      create_task!(tenant, %{task_type: :import_error, title: "Import error task"})
      create_task!(tenant, %{task_type: :policy_failure, title: "Policy failure task"})

      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")

      html = render(view)
      assert html =~ "Import error task"
      assert html =~ "Policy failure task"
    end

    test "errors type filter shows error tasks", %{conn: conn, tenant: tenant} do
      create_task!(tenant, %{task_type: :import_error, title: "Quarantine error"})

      {:ok, _view, html} = live(conn, ~p"/inbox?type=errors")
      assert html =~ "Finance Inbox"
      assert html =~ "Quarantine error"
    end
  end

  describe "status filtering" do
    test "shows open tasks by default", %{conn: conn, tenant: tenant} do
      create_task!(tenant, %{title: "Open task", status: :open})

      resolved_task = create_task!(tenant, %{title: "Resolved task"})

      Inbox.resolve_task(resolved_task, %{resolution_notes: "done"}, tenant: tenant.id)

      {:ok, _view, html} = live(conn, ~p"/inbox")
      assert html =~ "Open task"
      refute html =~ "Resolved task"
    end

    test "shows resolved tasks with status=resolved param", %{conn: conn, tenant: tenant} do
      task = create_task!(tenant, %{title: "Will be resolved"})

      Inbox.resolve_task(task, %{resolution_notes: "done"}, tenant: tenant.id)

      {:ok, _view, html} = live(conn, ~p"/inbox?status=resolved")
      assert html =~ "Will be resolved"
    end

    test "shows all tasks with status=all param", %{conn: conn, tenant: tenant} do
      create_task!(tenant, %{title: "Open one"})

      dismissed_task = create_task!(tenant, %{title: "Dismissed one"})

      Inbox.dismiss_task(dismissed_task, %{resolution_notes: "nope"}, tenant: tenant.id)

      {:ok, _view, html} = live(conn, ~p"/inbox?status=all")
      assert html =~ "Open one"
      assert html =~ "Dismissed one"
    end
  end

  describe "resolve event" do
    test "resolves a task and shows flash", %{conn: conn, tenant: tenant} do
      task = create_task!(tenant, %{title: "Task to resolve"})

      {:ok, view, _html} = live(conn, ~p"/inbox")

      html = render_click(view, "resolve", %{"id" => task.id})
      assert html =~ "Task resolved"
    end
  end

  describe "dismiss event" do
    test "keyboard dismiss refreshes the same task when the All filter keeps it visible", %{
      conn: conn,
      tenant: tenant
    } do
      task = create_task!(tenant, %{title: "Keep visible"})
      {:ok, view, _} = live(conn, ~p"/inbox/#{task.id}?status=all")

      render_keydown(view, "keydown", %{"key" => "d"})

      assert has_element?(view, "#inbox-detail-pane button[phx-click=reopen]")
    end

    test "dismisses a task and shows flash", %{conn: conn, tenant: tenant} do
      task = create_task!(tenant, %{title: "Task to dismiss"})

      {:ok, view, _html} = live(conn, ~p"/inbox")

      html = render_click(view, "dismiss", %{"id" => task.id})
      assert html =~ "Task dismissed"
    end
  end

  describe "search filtering" do
    test "filters tasks by search term", %{conn: conn, tenant: tenant} do
      create_task!(tenant, %{title: "Invoice import failed"})
      create_task!(tenant, %{title: "Payment reconciliation error"})

      {:ok, view, _html} = live(conn, ~p"/inbox")

      html = render_click(view, "filter_change", %{"search" => "Invoice"})

      assert html =~ "Invoice import failed"
      refute html =~ "Payment reconciliation error"
    end
  end

  describe "task selection" do
    test "selecting a task shows detail pane", %{conn: conn, tenant: tenant} do
      task = create_task!(tenant, %{title: "Selectable task", description: "Detail content here"})

      {:ok, view, _html} = live(conn, ~p"/inbox?type=errors")
      view |> element("#inbox-table-row-#{task.id}") |> render_click()
      assert_patch(view, ~p"/inbox/#{task.id}?type=errors")
      assert has_element?(view, "#inbox-detail-pane", "Selectable task")

      view |> element("#inbox-detail-pane button[title=Close]") |> render_click()
      assert_patch(view, ~p"/inbox?type=errors")
      refute has_element?(view, "#inbox-detail-pane")

      render_patch(view, ~p"/inbox/#{task.id}?type=errors")
      assert has_element?(view, "#inbox-detail-pane")
      render_patch(view, ~p"/inbox?type=errors")
      refute has_element?(view, "#inbox-detail-pane")
    end

    test "keyboard navigation and task actions update the URL", %{conn: conn, tenant: tenant} do
      task = create_task!(tenant, %{title: "Review me"})
      {:ok, view, _} = live(conn, ~p"/inbox")
      render_keydown(view, "keydown", %{"key" => "Enter"})
      assert_patch(view, ~p"/inbox/#{task.id}")

      render_keydown(view, "list_keydown", %{"key" => "Escape"})
      assert_patch(view, ~p"/inbox")
      refute has_element?(view, "#inbox-detail-pane")

      render_keydown(view, "keydown", %{"key" => "j"})
      assert_patch(view, ~p"/inbox/#{task.id}")
      render_click(view, "resolve", %{"id" => task.id})
      assert_patch(view, ~p"/inbox")
      refute has_element?(view, "#inbox-detail-pane")
    end
  end

  describe "bulk actions" do
    test "resolves selections across pages, clears selection, and keeps the audit details", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      tasks = for n <- 1..51, do: create_task!(tenant, %{title: "Review #{n}"})
      first = hd(tasks)
      last = List.last(tasks)

      {:ok, view, _} = live(conn, ~p"/inbox")
      render_click(view, "toggle_select", %{"id" => last.id})
      render_click(view, "next_page", %{})
      assert has_element?(view, "#inbox-table", first.title)
      render_click(view, "toggle_select", %{"id" => first.id})
      view |> element("button[phx-click=bulk_resolve]") |> render_click()

      refute has_element?(view, "button[phx-click=bulk_resolve]")
      assert has_element?(view, "#inbox-table", "Review 2")
      assert length(Inbox.list_open_tasks!(tenant: tenant.id)) == 49

      for selected <- [first, last] do
        task = Inbox.get_task!(selected.id, tenant: tenant.id)
        assert task.status == :resolved
        assert task.resolved_by_id == user.id
        assert task.resolution_notes == "Bulk resolved"
      end
    end

    test "dismiss reports partial failures and leaves a resolved task unchanged", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      valid = create_task!(tenant, %{})
      resolved = create_task!(tenant, %{status: :resolved})
      {:ok, view, _} = live(conn, ~p"/inbox?status=all")
      render_click(view, "select_all", %{})
      view |> element("button[phx-click=bulk_dismiss]") |> render_click()

      assert has_element?(view, "[role=alert]", "Dismissed 1 task, 1 failed")
      refute has_element?(view, "button[phx-click=bulk_dismiss]")
      dismissed = Inbox.get_task!(valid.id, tenant: tenant.id)
      assert dismissed.status == :dismissed
      assert dismissed.resolved_by_id == user.id
      assert Inbox.get_task!(resolved.id, tenant: tenant.id).status == :resolved
    end
  end

  describe "reopen event" do
    test "reopens a resolved task", %{conn: conn, tenant: tenant} do
      task = create_task!(tenant, %{title: "Reopenable task"})
      {:ok, resolved} = Inbox.resolve_task(task, %{resolution_notes: "done"}, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/inbox?status=resolved")

      html = render_click(view, "reopen", %{"id" => resolved.id})
      assert html =~ "Task re-opened"
    end
  end
end
