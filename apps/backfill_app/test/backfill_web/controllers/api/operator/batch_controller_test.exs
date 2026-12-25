# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Operator.BatchControllerTest do
  use BackfillWeb.ConnCase, async: false

  alias Backfill.Accounts.{OperatorSession, User}
  alias Backfill.{AccountsFixtures, ApiClientsFixtures, FinancialProposals, Repo, TenantsFixtures}
  alias Backfill.Domains.Ledger
  alias Backfill.FinancialProposals.{ReviewAccess, Workspace}
  alias Backfill.FinancialProposals.Workspace.Store.{Batch, Request}

  @path "/v1/proposal_batches"
  @password "fixture-only temporary password"

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, _, _, actor} = AccountsFixtures.member_fixture(%{tenant: tenant})

    user
    |> User.password_changeset(%{password: @password, password_confirmation: @password})
    |> Repo.update!()

    {:ok, login} =
      OperatorSession.create(
        %{"tenant_id" => tenant.id, "password" => @password, "email" => user.email},
        fn _ -> :ok end
      )

    opts = FinancialProposals.opts(actor)
    [cash] = Ledger.get_account_by_slot!("bank", opts)
    [expense] = Ledger.get_account_by_slot!("expense", opts)

    change = %{
      "action" => "create_journal",
      "payload" => %{
        "entry_date" => "2026-01-20",
        "currency" => "USD",
        "memo" => "Studio",
        "lines" => [
          %{"account_id" => cash.id, "credit_amount" => "4.50"},
          %{"account_id" => expense.id, "debit_amount" => "4.50"}
        ]
      }
    }

    %{token: login.token, actor: actor, opts: opts, change: change}
  end

  test "batch creation requires a single visible ASCII key", ctx do
    for key <- [nil, "two words", "noël", String.duplicate("x", 256)] do
      response = post_json(ctx.token, "", %{"title" => "Review"}, key)
      assert json_response(response, 400)["code"] == "invalid_idempotency_key"
    end
  end

  test "operator drafts keep their key through a rename, reload and execution", ctx do
    tag = String.duplicate("03", 64)
    batch = create(ctx, [Map.put(ctx.change, "draft_key", tag)])
    path = "/" <> batch["id"]
    assert [%{"draft_key" => ^tag, "id" => id}] = batch["items"]
    selection = %{"revision" => batch["revision"], "ids" => [id]}
    old = Map.put(selection, "fingerprint", preview(ctx, batch, selection)["fingerprint"])
    rename = %{"action" => "rename", "title" => "  Studio close  "}

    for invalid <- [
          [%{rename | "title" => "  "}],
          [%{rename | "title" => "Untrusted\nTitle"}],
          [rename, Map.put(ctx.change, "draft_key", "not-a-digest")],
          [rename, Map.put(ctx.change, "draft_key", String.slice(tag, 0, 127))],
          [rename, Map.put(ctx.change, "draft_key", tag <> "a")],
          [ctx.change, rename]
        ] do
      body = %{"revision" => batch["revision"], "changes" => invalid}
      assert json_response(post_json(ctx.token, path <> "/changes", body, "edit"), 422)
      assert json_response(get(auth(ctx.token), @path <> path), 200) == batch
    end

    body = %{"revision" => batch["revision"], "changes" => [rename]}
    renamed = json_response(post_json(ctx.token, path <> "/changes", body, "edit"), 200)
    assert renamed == %{batch | "title" => "Studio close", "revision" => batch["revision"] + 1}
    assert json_response(post_json(ctx.token, path <> "/changes", body, "edit"), 200) == renamed
    assert json_response(get(auth(ctx.token), @path <> path), 200) == renamed
    assert json_response(post_json(ctx.token, path <> "/execute", old, "old"), 409)
    assert Ledger.list_journal_entries!(ctx.opts) == []

    selection = %{selection | "revision" => renamed["revision"]}
    command = Map.put(selection, "fingerprint", preview(ctx, renamed, selection)["fingerprint"])
    result = json_response(post_json(ctx.token, path <> "/execute", command, "post"), 200)
    assert [%{"draft_key" => ^tag, "id" => ^id, "status" => "applied"}] = result["items"]
    assert json_response(get(auth(ctx.token), @path <> path), 200) == result
  end

  test "only the authenticated owner can read a batch, approve or replay it", ctx do
    api =
      ApiClientsFixtures.api_client_fixture(%{
        tenant: ctx.actor.tenant,
        scopes: ["*", "proposals:write"]
      })

    assert json_response(get(auth(api.token), @path), 401)
    assert json_response(post_json(api.token, "", %{"title" => "Private"}, "new"), 401)
    assert json_response(post_json(ctx.token, "", %{"title" => "Private"}, nil), 400)

    batch = create(ctx, [ctx.change, ctx.change])
    path = "/" <> batch["id"]
    assert json_response(get(auth(ctx.token), @path), 200)["data"] == [batch]
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.actor.tenant})
    assert {:error, :not_found} = Workspace.show(other, batch["id"])
    assert {:ok, []} = Workspace.list(other)

    [first, second] = batch["items"]
    select = %{"revision" => batch["revision"], "ids" => [first["id"]]}
    forecast = preview(ctx, batch, select)
    assert forecast["ready"]
    assert forecast["totals"] |> hd() |> Map.fetch!("debits") == "4.50"
    assert Ledger.list_journal_entries!(ctx.opts) == []

    cmd = Map.put(select, "fingerprint", forecast["fingerprint"])
    assert json_response(post_json(api.token, path <> "/execute", cmd, "execute"), 401)

    for tampered <- [
          %{cmd | "ids" => [second["id"]]},
          %{cmd | "revision" => 100},
          %{cmd | "fingerprint" => "abc"}
        ] do
      assert json_response(post_json(ctx.token, path <> "/execute", tampered, "execute"), 409)
    end

    assert Ledger.list_journal_entries!(ctx.opts) == []
    output = json_response(post_json(ctx.token, path <> "/execute", cmd, "execute"), 200)
    assert [%{"status" => "applied"}, %{"status" => "pending_review"}] = output["items"]
    assert json_response(post_json(ctx.token, path <> "/execute", cmd, "execute"), 200) == output
    assert json_response(post_json(ctx.token, path <> "/execute", cmd, "fresh"), 409)

    assert json_response(
             post_json(
               ctx.token,
               path <> "/execute",
               %{cmd | "ids" => [second["id"]]},
               "execute"
             ),
             409
           )

    assert [%{status: :posted}] = Ledger.list_journal_entries!(ctx.opts)
    OperatorSession.revoke(ctx.token)
    assert json_response(post_json(ctx.token, path <> "/execute", cmd, "execute"), 401)
  end

  test "a changed or expired preview cannot execute, and replacements are atomic", ctx do
    batch = create(ctx, [ctx.change])
    [item] = batch["items"]
    select = %{"revision" => batch["revision"], "ids" => [item["id"]]}
    cmd = Map.put(select, "fingerprint", preview(ctx, batch, select)["fingerprint"])
    id = batch["id"]

    Repo.with_tenant(ctx.actor.tenant.id, fn ->
      current = Repo.get!(Batch, id)
      Repo.update!(Ecto.Changeset.change(current, preview: %{current.preview | "expires" => 0}))
    end)

    assert {:error, :stale_proposal} = Workspace.execute(ctx.actor, id, cmd, "expired")
    cmd = %{cmd | "fingerprint" => preview(ctx, batch, select)["fingerprint"]}

    bad = %{
      "revision" => batch["revision"],
      "changes" => [%{"action" => "dismiss", "id" => item["id"]}, %{"action" => "run"}]
    }

    assert {:error, _} = Workspace.changes(ctx.actor, id, bad, "edit")
    assert json_response(get(auth(ctx.token), @path <> "/" <> id), 200) == batch
    edit = %{bad | "changes" => [hd(bad["changes"]), ctx.change]}
    assert {:ok, changed} = Workspace.changes(ctx.actor, id, edit, "edit")
    assert {:ok, ^changed} = Workspace.changes(ctx.actor, id, edit, "edit")
    assert [%{status: "dismissed"}, %{status: "pending_review"}] = changed.items
    assert {:error, :stale_proposal} = Workspace.execute(ctx.actor, id, cmd, "changed")
    assert Ledger.list_journal_entries!(ctx.opts) == []
  end

  test "an interrupted execution can finish after its key is lost", ctx do
    batch = create(ctx, [ctx.change, ctx.change, ctx.change])
    id = batch["id"]
    path = "/" <> id
    [first, second, unselected] = Enum.map(batch["items"], & &1["id"])
    select = %{"revision" => batch["revision"], "ids" => [first, second]}
    cmd = Map.put(select, "fingerprint", preview(ctx, batch, select)["fingerprint"])

    check = fn ->
      if Process.put(:approved_item, true), do: {:error, :unauthorized}, else: :ok
    end

    assert {:error, :unauthorized} = Workspace.execute(ctx.actor, id, cmd, "lost", check)
    saved = json_response(get(auth(ctx.token), @path <> path), 200)
    assert saved["resume"] == cmd

    # Only the owner's saved decision can continue, whatever the key.
    for changed <- [
          %{cmd | "ids" => [second]},
          %{cmd | "ids" => [first, second, unselected]},
          %{cmd | "revision" => saved["revision"]},
          %{cmd | "fingerprint" => String.duplicate("0", 64)}
        ] do
      assert json_response(post_json(ctx.token, path <> "/execute", changed, "new"), 409)
    end

    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.actor.tenant})
    assert {:error, :stale_proposal} = Workspace.execute(other, id, cmd, "new")
    assert [_] = Ledger.list_journal_entries!(ctx.opts)

    done = json_response(post_json(ctx.token, path <> "/execute", saved["resume"], "new"), 200)
    refute Map.has_key?(done, "resume")
    assert Enum.map(done["items"], & &1["status"]) == ~w(applied applied pending_review)

    for key <- ["new", "lost"] do
      assert json_response(post_json(ctx.token, path <> "/execute", cmd, key), 200) == done
    end

    assert length(Ledger.list_journal_entries!(ctx.opts)) == 2
    assert json_response(post_json(ctx.token, path <> "/execute", cmd, "later"), 409)

    dismiss = %{
      "revision" => done["revision"],
      "changes" => [%{"action" => "dismiss", "id" => unselected}]
    }

    assert json_response(post_json(ctx.token, path <> "/changes", dismiss, "dismiss"), 200)
  end

  test "a disconnect after a committed item leaves an exact resumable selection", ctx do
    batch = create(ctx, [ctx.change, ctx.change])
    id = batch["id"]
    select = %{"revision" => batch["revision"], "ids" => Enum.map(batch["items"], & &1["id"])}
    cmd = Map.put(select, "fingerprint", preview(ctx, batch, select)["fingerprint"])

    check = fn ->
      if Process.put(:approved_item, true), do: {:error, :unauthorized}, else: :ok
    end

    assert {:error, :unauthorized} = Workspace.execute(ctx.actor, id, cmd, "approve", check)

    assert {:ok, %{resume: ^cmd, items: [%{status: "applied"}, %{status: "pending_review"}]}} =
             Workspace.show(ctx.actor, id)

    assert {:error, :stale_proposal} =
             Workspace.changes(
               ctx.actor,
               id,
               %{"revision" => batch["revision"] + 1, "changes" => [ctx.change]},
               "late"
             )

    assert [%{status: :posted}] = Ledger.list_journal_entries!(ctx.opts)
    assert {:ok, done} = Workspace.execute(ctx.actor, id, cmd, "approve")
    refute Map.has_key?(done, :resume)
    assert Enum.all?(done.items, &(&1.status == "applied"))
    assert length(Ledger.list_journal_entries!(ctx.opts)) == 2

    Repo.with_tenant(ctx.actor.tenant.id, fn ->
      req = Repo.get_by!(Request, batch_id: id, operation: "execute")
      assert map_size(req.receipts) == 2
      assert req.owner_id == ctx.actor.user.id
      assert req.approval["selection"] == cmd
    end)
  end

  test "accountants can execute their own journals without acquiring receivables or banking writes",
       ctx do
    {_, _, _, actor} =
      AccountsFixtures.user_with_role_fixture(:accountant, %{tenant: ctx.actor.tenant})

    refute Backfill.Permissions.has_permission?(actor, "finance:write")
    assert {:ok, batch} = Workspace.create(actor, %{"title" => "Accrual"}, "new")

    for kind <- [:bank_category, :bank_deposit, :invoice_import, :payment] do
      refute ReviewAccess.allowed?(actor, kind)
    end

    changes = %{"revision" => batch.revision, "changes" => [ctx.change]}
    assert {:ok, staged} = Workspace.changes(actor, batch.id, changes, "journal")
    select = %{"revision" => staged.revision, "ids" => [hd(staged.items).id]}
    assert {:ok, forecast} = Workspace.preview(actor, batch.id, select)
    assert forecast.ready
    request = Map.put(select, "fingerprint", forecast.fingerprint)

    assert {:ok, %{items: [%{status: "applied"}]}} =
             Workspace.execute(actor, batch.id, request, "execute")

    assert [%{status: :posted}] = Ledger.list_journal_entries!(ctx.opts)
  end

  defp create(ctx, changes) do
    body = %{"title" => "Studio journals"}
    batch = json_response(post_json(ctx.token, "", body, "create"), 201)
    assert json_response(post_json(ctx.token, "", body, "create"), 201) == batch
    params = %{"revision" => batch["revision"], "changes" => changes}
    json_response(post_json(ctx.token, "/" <> batch["id"] <> "/changes", params, "stage"), 200)
  end

  defp preview(ctx, batch, selection) do
    json_response(post_json(ctx.token, "/" <> batch["id"] <> "/preview", selection, nil), 200)
  end

  defp auth(token), do: put_req_header(build_conn(), "authorization", "Bearer " <> token)

  defp post_json(token, path, body, key) do
    conn = auth(token) |> put_req_header("content-type", "application/json")
    conn = if key, do: put_req_header(conn, "idempotency-key", key), else: conn
    post(conn, @path <> path, Jason.encode!(body))
  end
end
