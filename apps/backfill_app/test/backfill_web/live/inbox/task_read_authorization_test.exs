# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.TaskReadAuthorizationTest do
  use BackfillWeb.ConnCase, async: true

  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Inbox}
  alias BackfillWeb.InboxLive.{TaskActions, TaskFiltering}

  setup :register_and_log_in_user

  setup %{tenant: tenant} do
    task =
      Inbox.create_task!(%{tenant_id: tenant.id, task_type: :csv_review, title: "Review import"},
        tenant: tenant.id
      )

    account =
      Banking.create_bank_account!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "test-feed",
          name: "Checking",
          institution_name: "Test bank",
          account_type: "checking",
          currency: "USD"
        },
        tenant: tenant.id
      )

    transaction =
      Banking.create_bank_transaction!(
        %{
          tenant_id: tenant.id,
          bank_account_id: account.id,
          source_system: "test",
          source_id: "inbox-txn",
          amount: Decimal.new("50"),
          currency: "USD",
          posted_at: DateTime.utc_now(),
          description: "Inbox deposit",
          transaction_type: "other"
        },
        tenant: tenant.id
      )

    socket =
      %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
      |> Phoenix.Component.assign(%{
        tenant: tenant,
        actor: Actor.for_api_client(tenant, scopes: ["finance:read"]),
        live_action: :show,
        selected_id: nil,
        detail_source: nil,
        type_filter: "all",
        status_filter: "open",
        per_page: 50,
        page: 1
      })
      |> TaskFiltering.load_tasks()

    %{task: task, transaction: transaction, inbox_socket: socket}
  end

  test "denied reads clear inbox data, counts and an open detail on refresh or selection", %{
    tenant: tenant,
    task: task,
    transaction: transaction,
    inbox_socket: socket
  } do
    assert socket.assigns.status_counts.open == 2
    assert socket.assigns.counts_by_type.transactions == 1

    for record <- [task, transaction],
        actor <- [nil, Actor.for_api_client(tenant, scopes: ["banking:read"])] do
      selected = TaskActions.select_task(socket, record.id)
      assert selected.assigns.detail.id == record.id

      denied =
        Phoenix.Component.assign(selected, %{
          actor: actor,
          vendors: [:old],
          doc_review_bank_accounts: [:old],
          selected_bank_account_id: "old",
          document_preview_url: "old"
        })

      refreshed = TaskFiltering.load_tasks(denied)
      assert refreshed.assigns.tasks == []
      assert refreshed.assigns.status_counts == %{open: 0, resolved: 0, dismissed: 0, all: 0}
      assert refreshed.assigns.counts_by_type.all == 0

      for cleared <- [refreshed, TaskActions.select_task(denied, record.id)] do
        assert cleared.assigns.selected_id == nil
        assert cleared.assigns.detail == nil
        assert cleared.assigns.detail_source == nil
        assert cleared.assigns.selected_bank_account_id == nil
        assert cleared.assigns.document_preview_url == nil
        assert cleared.assigns.vendors == []
        assert cleared.assigns.doc_review_bank_accounts == []
      end
    end
  end

  test "an inbox link opens an eligible off-page transaction and clears it after exclusion", %{
    inbox_socket: socket,
    transaction: transaction,
    tenant: tenant
  } do
    socket =
      Phoenix.Component.assign(socket, %{per_page: 1, sort_field: "title", sort_dir: :desc})

    params = %{"id" => transaction.id}

    assert {:noreply, selected} = BackfillWeb.InboxLive.handle_params(params, "", socket)
    assert [%{source: :inbox_task}] = selected.assigns.tasks
    assert selected.assigns.detail_source == :bank_transaction
    assert selected.assigns.detail.id == transaction.id

    Banking.exclude_bank_transaction!(transaction, %{}, tenant: tenant.id)

    for cleared <- [
          TaskFiltering.load_tasks(selected),
          TaskActions.select_task(socket, transaction.id)
        ] do
      assert cleared.assigns.selected_id == nil
      assert cleared.assigns.detail == nil
      assert cleared.assigns.detail_source == nil
      assert cleared.assigns.categorize_form == %{}
    end
  end

  test "off-page links cannot open transactions outside the status or actor scope", %{
    inbox_socket: socket,
    tenant: tenant,
    task: task,
    transaction: transaction
  } do
    selected = TaskActions.select_task(socket, task.id)

    for attrs <- [
          %{status_filter: "resolved"},
          %{actor: Actor.for_api_client(tenant, scopes: ["banking:read"])}
        ] do
      cleared =
        selected
        |> Phoenix.Component.assign(attrs)
        |> TaskFiltering.load_tasks()
        |> TaskActions.select_task(transaction.id)

      assert cleared.assigns.detail == nil
      assert cleared.assigns.selected_id == nil
      assert cleared.assigns.detail_source == nil
    end
  end

  test "select all follows the visible IDs across equal-size pages", %{
    inbox_socket: socket,
    tenant: tenant,
    task: task
  } do
    blocked =
      Inbox.create_task!(
        %{
          tenant_id: tenant.id,
          task_type: :import_error,
          title: "Unavailable retry",
          metadata: %{"workflow" => "document_extraction.invoice"}
        },
        tenant: tenant.id
      )

    socket =
      socket
      |> Phoenix.Component.assign(%{
        selected_ids: MapSet.new(),
        per_page: 1,
        sort_field: "title",
        sort_dir: :desc
      })
      |> TaskFiltering.load_tasks()

    assert {:noreply, first} = TaskActions.handle_select_all(socket)
    assert first.assigns.selected_ids == MapSet.new([blocked.id])
    assert first.assigns.selected_retry_blocked_ids == first.assigns.selected_ids

    assert {:noreply, next} = TaskActions.handle_next_page(first)
    assert {:noreply, second} = TaskActions.handle_select_all(next)
    assert second.assigns.selected_ids == MapSet.new([task.id])
    assert second.assigns.selected_retry_blocked_ids == MapSet.new()

    assert {:noreply, cleared} = TaskActions.handle_select_all(second)
    assert cleared.assigns.selected_ids == MapSet.new()
  end

  test "an action by id requires permission to read the task", %{
    tenant: tenant,
    task: task,
    inbox_socket: socket
  } do
    Inbox.resolve_task!(task, %{resolution_notes: "Completed"}, tenant: tenant.id)
    actor = Actor.for_api_client(tenant, scopes: ["finance:write"])
    socket = Phoenix.Component.assign(socket, :actor, actor)

    assert {:noreply, updated} = TaskActions.handle_reopen(%{"id" => task.id}, socket)
    assert updated.assigns.flash["error"] == "Task not found"
    assert Inbox.get_task!(task.id, tenant: tenant.id).status == :resolved
  end

  test "a selected task survives moving off page and is cleared when it disappears", %{
    task: task,
    inbox_socket: socket,
    tenant: tenant
  } do
    selected =
      socket
      |> TaskActions.select_task(task.id)
      |> Phoenix.Component.assign(%{per_page: 1, page: 1, sort_field: "title", sort_dir: :asc})
      |> TaskFiltering.load_tasks()

    assert [%{source: :bank_transaction}] = selected.assigns.tasks
    assert selected.assigns.detail.id == task.id
    assert selected.assigns.selected_id == task.id
    assert selected.assigns.total_pages == 2

    Inbox.delete_task!(task, tenant: tenant.id)
    refreshed = TaskFiltering.load_tasks(selected)
    assert refreshed.assigns.selected_id == nil
    assert refreshed.assigns.detail == nil
    assert refreshed.assigns.total_pages == 1
  end

  test "filtering a readable transaction out of the list preserves the open detail", %{
    transaction: transaction,
    inbox_socket: socket
  } do
    selected = TaskActions.select_task(socket, transaction.id)

    filtered =
      selected
      |> Phoenix.Component.assign(%{
        status_filter: "resolved",
        categorize_form: %{"category" => "edited"}
      })
      |> TaskFiltering.load_tasks()

    assert filtered.assigns.tasks == []
    assert filtered.assigns.status_counts == %{open: 2, resolved: 0, dismissed: 0, all: 2}
    assert filtered.assigns.detail.id == transaction.id
    assert filtered.assigns.categorize_form == %{"category" => "edited"}

    for key <- ["d", "r"] do
      assert {:noreply, ^filtered} = TaskActions.handle_keydown(%{"key" => key}, filtered)
    end

    missing = TaskActions.select_task(filtered, Ecto.UUID.generate())
    assert missing.assigns.detail == nil
    assert missing.assigns.categorize_form == %{}
  end
end
