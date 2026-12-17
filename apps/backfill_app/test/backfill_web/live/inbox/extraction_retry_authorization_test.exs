# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.ExtractionRetryAuthorizationTest do
  use BackfillWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Backfill.Accounts.Authentication
  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Domains.Import
  alias Backfill.Domains.Inbox
  alias Backfill.Inbox.DocumentExtractionRetry
  alias Backfill.Repo
  alias Backfill.Resources.TenantUser
  alias BackfillWeb.InboxLive.DocumentReviewHandlers

  setup do
    previous = Application.get_env(:backfill, Backfill.AnthropicClient)
    Application.put_env(:backfill, Backfill.AnthropicClient, api_key: "synthetic-retry-key")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backfill, Backfill.AnthropicClient, previous),
        else: Application.delete_env(:backfill, Backfill.AnthropicClient)
    end)

    :ok
  end

  test "unconfigured extraction leaves the review and queue unchanged", %{conn: conn} do
    Application.put_env(:backfill, Backfill.AnthropicClient, api_key: " ")
    {user, tenant, _membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :member})
    {task, upload} = retry_fixture(tenant)
    {:ok, view, _html} = live(native_session(conn, user, tenant), "/inbox/#{task.id}")
    assert render_click(view, "retry_extraction", %{}) =~ "AI provider is not configured"
    assert_unchanged(task, upload)
  end

  test "viewer retry leaves the review task and extraction queue unchanged", %{conn: conn} do
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :viewer})
    {task, upload} = retry_fixture(tenant)
    actor = Actor.new(user, tenant, membership)

    assert {:error, _} =
             Inbox.dismiss_task(task, %{resolved_by_id: user.id}, tenant: tenant.id, actor: actor)

    {:ok, view, _html} = live(native_session(conn, user, tenant), "/inbox/#{task.id}")

    assert render_click(view, "retry_extraction", %{}) =~
             "Your current role cannot retry document extraction"

    assert_unchanged(task, upload)
  end

  test "member retry starts the selected task and enqueues its upload", %{conn: conn} do
    {user, tenant, _membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :member})
    {task, upload} = retry_fixture(tenant)
    {:ok, view, _html} = live(native_session(conn, user, tenant), "/inbox/#{task.id}")

    assert render_click(view, "retry_extraction", %{}) =~ "Retrying document extraction"

    started = Inbox.get_task!(task.id, tenant: tenant.id, authorize?: false)
    assert started.status == :in_progress
    assert is_nil(started.resolved_at)
    assert [%Oban.Job{args: args}] = extraction_jobs(upload.id)
    assert args == %{"tenant_id" => tenant.id, "upload_id" => upload.id}
  end

  test "handler rejects an actor from another tenant before either side effect" do
    {_user, tenant, _membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :member})
    {task, upload} = retry_fixture(tenant)

    {other_user, other_tenant, other_membership} =
      AccountsFixtures.user_with_tenant_fixture(%{role: :member})

    socket =
      %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
      |> Phoenix.Component.assign(%{
        tenant: tenant,
        detail: task,
        current_user: other_user,
        actor: Actor.new(other_user, other_tenant, other_membership)
      })

    assert {:noreply, denied} = DocumentReviewHandlers.handle_retry_extraction(%{}, socket)
    assert denied.assigns.flash["error"] =~ "Your current role cannot retry"
    assert_unchanged(task, upload)
  end

  test "member cannot select another tenant's task" do
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :member})
    {_other_user, other_tenant, _other_membership} = AccountsFixtures.user_with_tenant_fixture()
    {task, upload} = retry_fixture(other_tenant)

    assert {:error, :invalid_retry_source} =
             DocumentExtractionRetry.enqueue(tenant, task.id, Actor.new(user, tenant, membership))

    assert_unchanged(task, upload)
  end

  test "member cannot retry a local task that references a foreign upload" do
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :member})
    {_other_user, other_tenant, _other_membership} = AccountsFixtures.user_with_tenant_fixture()
    {_other_task, upload} = retry_fixture(other_tenant)
    task = review_task(tenant, upload)

    assert {:error, :invalid_retry_source} =
             DocumentExtractionRetry.enqueue(tenant, task.id, Actor.new(user, tenant, membership))

    assert_unchanged(task, upload)
  end

  test "cached member actor cannot retry after role demotion" do
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :member})
    {task, upload} = retry_fixture(tenant)
    actor = Actor.new(user, tenant, membership)

    Repo.with_tenant(tenant.id, fn ->
      TenantUser
      |> where([row], row.id == ^membership.id)
      |> Repo.update_all(set: [role: :viewer])
    end)

    assert {:error, :forbidden} = DocumentExtractionRetry.enqueue(tenant, task.id, actor)
    assert_unchanged(task, upload)
  end

  test "cached member actor cannot retry after membership removal" do
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :member})
    {task, upload} = retry_fixture(tenant)
    actor = Actor.new(user, tenant, membership)

    Repo.with_tenant(tenant.id, fn ->
      TenantUser |> where([row], row.id == ^membership.id) |> Repo.delete_all()
    end)

    assert {:error, :forbidden} = DocumentExtractionRetry.enqueue(tenant, task.id, actor)
    assert_unchanged(task, upload)
  end

  test "cached member actor cannot retry after user deactivation" do
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :member})
    {task, upload} = retry_fixture(tenant)
    actor = Actor.new(user, tenant, membership)

    user
    |> Ecto.Changeset.change(deactivated_at: DateTime.utc_now())
    |> Repo.update!()

    assert {:error, :forbidden} = DocumentExtractionRetry.enqueue(tenant, task.id, actor)
    assert_unchanged(task, upload)
  end

  for action <- [:resolve_task!, :dismiss_task!] do
    test "retry does not reopen a task closed with #{action}" do
      {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{role: :member})
      {task, upload} = retry_fixture(tenant)
      task = apply(Inbox, unquote(action), [task, %{}, [tenant: tenant.id, authorize?: false]])

      assert {:error, :invalid_retry_source} =
               DocumentExtractionRetry.enqueue(
                 tenant,
                 task.id,
                 Actor.new(user, tenant, membership)
               )

      assert_unchanged(task, upload)
    end
  end

  defp retry_fixture(tenant) do
    upload =
      Import.create_upload!(
        %{tenant_id: tenant.id, filename: "retry-test.pdf", content_type: "application/pdf"},
        tenant: tenant.id,
        authorize?: false
      )

    {review_task(tenant, upload), upload}
  end

  defp review_task(tenant, upload) do
    Inbox.create_task!(
      %{
        tenant_id: tenant.id,
        task_type: :document_review,
        source_type: "upload",
        source_id: upload.id,
        title: "Failed extraction",
        metadata: %{
          "upload_id" => upload.id,
          "document_type" => "unknown",
          "extraction_failed" => true,
          "filename" => upload.filename
        }
      },
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp native_session(conn, user, tenant) do
    init_test_session(conn, %{
      "user_token" => Authentication.generate_session_token(user),
      "current_tenant_id" => tenant.id
    })
  end

  defp assert_unchanged(task, upload) do
    current = Inbox.get_task!(task.id, tenant: task.tenant_id, authorize?: false)
    assert current.status == task.status
    assert current.resolved_by_id == task.resolved_by_id
    assert extraction_jobs(upload.id) == []
  end

  defp extraction_jobs(upload_id) do
    Repo.all(
      from(job in Oban.Job,
        where:
          job.worker == "Backfill.Workers.DocumentExtractionWorker" and
            fragment("?->>'upload_id'", job.args) == ^upload_id
      )
    )
  end
end
