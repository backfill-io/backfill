# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbox.TaskResolutionTest do
  use Backfill.DataCase, async: true

  alias Backfill.{AccountsFixtures, Actor, Quarantine, TenantsFixtures}
  alias Backfill.Domains.Inbox
  alias Backfill.Inbox.TaskResolution

  setup do
    {user, tenant, _, actor} = AccountsFixtures.admin_fixture()
    %{user: user, tenant: tenant, opts: [tenant: tenant.id, actor: actor]}
  end

  test "resolve batches task and source reads at the page boundary and attributes each write",
       ctx do
    {first_record, first} = quarantine_task!(ctx)
    {second_record, second} = quarantine_task!(ctx)

    linked =
      task!(ctx.tenant, %{
        task_type: :import_error,
        metadata: %{"quarantine_id" => String.upcase(first_record.id)}
      })

    others = for _ <- 1..48, do: task!(ctx.tenant, %{}).id
    ids = [first.id, linked.id] ++ others ++ [second.id]
    params = %{resolved_by_id: ctx.user.id, resolution_notes: "Bulk resolved"}

    attach(&__MODULE__.record_reads/4, self())
    results = TaskResolution.transition_selected(:resolve, ids, params, ctx.opts)
    assert results == Enum.map(ids, &{&1, :ok})

    assert_received {:read, "inbox_tasks", 50}
    assert_received {:read, "inbox_tasks", 1}
    assert_received {:read, "quarantine_records", 1}
    assert_received {:read, "quarantine_records", 1}
    refute_received {:read, _, _}

    tasks = Inbox.list_tasks!(ctx.opts)
    assert length(tasks) == 51

    for task <- tasks do
      assert task.status == :resolved
      assert task.resolution_type == :completed
      assert task.resolution_notes == "Bulk resolved"
      assert task.resolved_by_id == ctx.user.id
      assert task.resolved_at
    end

    for record <- [first_record, second_record] do
      assert %{status: :resolved, resolved_by: "inbox", resolution: "Bulk resolved"} =
               Quarantine.get!(record.id, ctx.opts)
    end
  end

  test "dismiss loads metadata-linked sources once and retains individual errors", ctx do
    {record, original} = quarantine_task!(ctx)

    linked =
      task!(ctx.tenant, %{
        task_type: :import_error,
        metadata: %{"quarantine_record_id" => record.id}
      })

    resolved = task!(ctx.tenant, %{status: :resolved})
    other = TenantsFixtures.tenant_fixture()
    foreign = task!(other, %{})
    ids = [resolved.id, "bad id", foreign.id, linked.id, String.upcase(linked.id)]

    attach(&__MODULE__.record_reads/4, self())

    results =
      TaskResolution.transition_selected(:dismiss, ids, %{resolved_by_id: ctx.user.id}, ctx.opts)

    assert [
             {_, {:error, invalid}},
             {"bad id", {:error, :not_found}},
             {_, {:error, :not_found}},
             {_, :ok}
           ] = results

    assert Exception.message(invalid) =~ "cannot dismiss a resolved task"
    assert_received {:read, "inbox_tasks", 2}
    assert_received {:read, "quarantine_records", 1}
    refute_received {:read, _, _}

    assert %{status: :failed, resolved_by: "inbox", resolution: "Dismissed via inbox"} =
             Quarantine.get!(record.id, ctx.opts)

    assert Inbox.get_task!(resolved.id, ctx.opts).status == :resolved
    assert Inbox.get_task!(original.id, ctx.opts).status == :open
    assert Inbox.get_task!(foreign.id, tenant: other.id).status == :open
    dismissed = Inbox.get_task!(linked.id, ctx.opts)
    assert dismissed.resolved_by_id == ctx.user.id
    assert dismissed.resolution_type == :dismissed
    assert dismissed.status == :dismissed
  end

  test "invalid draft and terminal transitions do not prevent resolving an eligible task", ctx do
    dismissed = task!(ctx.tenant, %{status: :dismissed})

    draft =
      task!(ctx.tenant, %{task_type: :journal_entry_review, source_id: Ecto.UUID.generate()})

    valid = task!(ctx.tenant, %{})

    assert [{_, {:error, terminal_error}}, {_, {:error, draft_error}}, {_, :ok}] =
             TaskResolution.transition_selected(
               :resolve,
               [dismissed.id, draft.id, valid.id],
               %{},
               ctx.opts
             )

    assert Exception.message(terminal_error) =~ "cannot resolve a dismissed task"
    assert Exception.message(draft_error) =~ "review and post the journal entry"
    assert Inbox.get_task!(draft.id, ctx.opts).status == :open
    assert Inbox.get_task!(valid.id, ctx.opts).status == :resolved
  end

  test "both read and write access are required under the supplied tenant", ctx do
    {record, task} = quarantine_task!(ctx)
    {_, _, _, other_actor} = AccountsFixtures.admin_fixture()

    for actor <- [
          nil,
          other_actor,
          Actor.for_api_client(ctx.tenant, scopes: ["finance:read"]),
          Actor.for_api_client(ctx.tenant, scopes: ["finance:write"])
        ],
        action <- [:resolve, :dismiss] do
      assert [{_, {:error, _}}] =
               TaskResolution.transition_selected(action, [task.id], %{},
                 tenant: ctx.tenant.id,
                 actor: actor
               )
    end

    assert Inbox.get_task!(task.id, ctx.opts).status == :open
    assert Quarantine.get!(record.id, ctx.opts).status == :open
  end

  test "a change after the batch read cannot overwrite a newer terminal state", ctx do
    {record, task} = quarantine_task!(ctx)
    attach(&__MODULE__.dismiss_after_read/4, {self(), task, ctx.opts})

    assert [{_, {:error, _}}] =
             TaskResolution.transition_selected(:resolve, [task.id], %{}, ctx.opts)

    assert Inbox.get_task!(task.id, ctx.opts).status == :dismissed
    assert Quarantine.get!(record.id, ctx.opts).status == :open
  end

  defp attach(callback, opts) do
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, [:backfill, :repo, :query], callback, {handler, opts})
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def record_reads(
        _,
        _,
        %{source: source, query: "SELECT" <> _, result: {:ok, %{num_rows: rows}}},
        {_, pid}
      )
      when pid == self() and source in ["inbox_tasks", "quarantine_records"] do
    send(pid, {:read, source, rows})
  end

  def record_reads(_, _, _, _), do: :ok

  def dismiss_after_read(
        _,
        _,
        %{source: "inbox_tasks", query: "SELECT" <> _},
        {handler, {pid, task, opts}}
      )
      when pid == self() do
    :telemetry.detach(handler)
    Inbox.dismiss_task!(task, %{}, opts)
  end

  def dismiss_after_read(_, _, _, _), do: :ok

  defp task!(tenant, attrs) do
    defaults = %{tenant_id: tenant.id, title: "Check import", task_type: :csv_review}
    Inbox.create_task!(Map.merge(defaults, attrs), tenant: tenant.id)
  end

  defp quarantine_task!(ctx) do
    {:ok, record} =
      Quarantine.create(%{
        tenant_id: ctx.tenant.id,
        workflow: "inbound.customer",
        reason: "invalid_payload",
        details: %{},
        payload: %{"id" => Ecto.UUID.generate()}
      })

    {record, Inbox.get_task_for_source!("quarantine_record", record.id, ctx.opts)}
  end
end
