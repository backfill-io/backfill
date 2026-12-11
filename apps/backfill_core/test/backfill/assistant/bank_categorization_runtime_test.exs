# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.BankCategorizationRuntimeTest do
  use Backfill.DataCase, async: false

  alias Backfill.{AccountsFixtures, Actor, AnthropicClient, Assistant, Tenants, TenantsFixtures}
  alias Backfill.Assistant.Runtime
  alias Backfill.Domains.Assistant, as: Store
  alias Backfill.Domains.{Banking, Ledger}

  setup do
    Req.Test.set_req_test_to_shared()
    previous = Application.get_env(:backfill, AnthropicClient)

    Application.put_env(:backfill, AnthropicClient,
      api_key: "synthetic-key",
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backfill, AnthropicClient, previous),
        else: Application.delete_env(:backfill, AnthropicClient)
    end)

    owner = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(owner, {:provider, self(), Jason.decode!(body)})

      receive do
        {:respond, events} ->
          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.send_resp(
            200,
            Enum.map_join(events, &("data: " <> Jason.encode!(&1) <> "\n\n"))
          )
      after
        10_000 -> flunk("No scripted provider response")
      end
    end)

    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    actor = Actor.new(user, tenant, membership)
    {:ok, tenant} = Tenants.update_tenant(tenant, %{assistant_enabled: true}, actor: actor)
    actor = %{actor | tenant: tenant}

    conversation =
      Store.create_conversation!(
        %{tenant_id: tenant.id, title: "Checking account"},
        Assistant.opts(actor)
      )

    %{actor: actor, conversation: conversation}
  end

  test "account-wide chat saves pending rows across pages, including a seventh tool round", ctx do
    opts = Assistant.opts(ctx.actor)
    bank = bank_with_transactions(ctx.actor, 26)

    expenses =
      Ledger.list_canonical_accounts!(opts) |> Enum.filter(&(&1.type == "expense" and &1.active))

    [first_account, second_account | _] = expenses

    {:ok, pid} =
      Runtime.start(
        ctx.actor,
        ctx.conversation.id,
        "Categorize my Example Bank transactions",
        nil,
        []
      )

    monitor = Process.monitor(pid)
    {provider, request} = next_request()
    assert request["system"] =~ "categorize_bank_transactions"

    tool_call(
      provider,
      "find_bank_accounts",
      %{query: "Example Bank"},
      "I’ll check the account."
    )

    {provider, %{"bank_accounts" => [%{"id" => bank_id}]}} = next_result()
    assert bank_id == bank.id

    tool_call(provider, "list_bank_transactions", %{bank_account_id: bank_id})
    {provider, %{"transactions" => first, "next_cursor" => cursor}} = next_result()
    assert length(first) == 25
    assert is_binary(cursor)

    tool_call(provider, "find_accounts", %{query: first_account.name})
    {provider, _accounts} = next_result()
    tool_call(provider, "categorize_bank_transactions", edits(bank_id, first, first_account.id))
    {provider, saved} = next_result()
    assert batch_count(saved) == 25

    tool_call(provider, "list_bank_transactions", %{bank_account_id: bank_id, cursor: cursor})
    {provider, %{"transactions" => [last], "next_cursor" => nil}} = next_result()
    tool_call(provider, "find_accounts", %{query: second_account.name})
    {provider, _accounts} = next_result()
    tool_call(provider, "categorize_bank_transactions", edits(bank_id, [last], second_account.id))
    {provider, saved} = next_result()
    assert batch_count(saved) == 1
    send(provider, {:respond, text_events("Saved 26 categories.") ++ stop_events("end_turn")})

    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 10_000
    {:ok, messages} = Assistant.messages(ctx.actor, ctx.conversation.id)
    assert %{status: :complete, data: data, text: text} = List.last(messages)
    assert text == "I’ll check the account.\n\nSaved 26 categories."

    pages = Enum.filter(data["cards"], &(&1["tool"] == "list_bank_transactions"))
    assert Enum.map(pages, & &1["result"]["page_count"]) == [25, 1]
    refute Enum.any?(pages, &Map.has_key?(&1["result"], "transactions"))

    for row <- first, do: assert_saved!(row["id"], first_account.id, opts)
    assert_saved!(last["id"], second_account.id, opts)
  end

  test "a selected charge can be categorized without expanding the request to its account", ctx do
    opts = Assistant.opts(ctx.actor)
    bank = bank_with_transactions(ctx.actor, 2)
    [selected, other] = Banking.list_bank_transactions_for_account!(bank.id, opts)
    account = Ledger.list_canonical_accounts!(opts) |> Enum.find(&(&1.type == "expense"))
    selection = %{"type" => "bank_transaction", "id" => selected.id}

    {:ok, pid} =
      Runtime.start(
        ctx.actor,
        ctx.conversation.id,
        "Categorize this transaction as #{account.name}",
        selection,
        []
      )

    monitor = Process.monitor(pid)
    {provider, request} = next_request()
    assert request["system"] =~ selected.id
    refute request["system"] =~ other.id

    row = %{"id" => selected.id, "updated_at" => DateTime.to_iso8601(selected.updated_at)}
    tool_call(provider, "categorize_bank_transactions", edits(bank.id, [row], account.id))
    {provider, result} = next_result()
    assert batch_count(result) == 1
    send(provider, {:respond, text_events("Saved the category.") ++ stop_events("end_turn")})
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 10_000
    assert_saved!(selected.id, account.id, opts)
    assert is_nil(Banking.get_bank_transaction!(other.id, opts).expense_account_id)
  end

  test "retry includes the last page location and saved batch receipts", ctx do
    opts = Assistant.opts(ctx.actor)
    base = %{tenant_id: ctx.actor.tenant.id, conversation_id: ctx.conversation.id}
    request = "Categorize my checking charges"
    user = Store.create_message!(Map.merge(base, %{role: :user, text: request}), opts)

    cards = [
      %{
        "tool" => "list_bank_transactions",
        "result" => %{"cursor" => "page-two", "page_count" => 4}
      },
      %{
        "tool" => "categorize_bank_transactions",
        "result" => %{"result" => %{"categorized_count" => 3}}
      }
    ]

    previous =
      Store.create_message!(
        Map.merge(base, %{
          role: :assistant,
          status: :interrupted,
          data: %{"request_text" => request, "user_message_id" => user.id, "cards" => cards}
        }),
        opts
      )

    {:ok, pid} = Runtime.retry(ctx.actor, previous.id)
    monitor = Process.monitor(pid)
    {provider, %{"messages" => [%{"role" => "user", "content" => content}]}} = next_request()
    assert [%{"text" => ^request}, %{"text" => context}] = content
    assert context =~ Jason.encode!(cards)

    send(provider, {:respond, stop_events("end_turn")})
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 10_000
  end

  defp bank_with_transactions(actor, count) do
    opts = Assistant.opts(actor)

    bank =
      Banking.create_bank_account!(
        %{
          tenant_id: actor.tenant.id,
          source_id: Ash.UUID.generate(),
          source_system: "test",
          institution_name: "Example Bank",
          name: "Business Checking",
          account_type: "checking",
          currency: "USD"
        },
        opts
      )

    for n <- 1..count do
      Banking.create_bank_transaction!(
        %{
          tenant_id: actor.tenant.id,
          bank_account_id: bank.id,
          source_id: Ash.UUID.generate(),
          source_system: "test",
          posted_at: DateTime.add(~U[2026-03-02 00:00:00Z], n, :second),
          description: "Software service #{n}",
          amount: "-10.00",
          currency: "USD"
        },
        opts
      )
    end

    bank
  end

  defp assert_saved!(id, account_id, opts) do
    assert %{status: :pending, expense_account_id: ^account_id} =
             Banking.get_bank_transaction!(id, opts)
  end

  defp edits(bank_id, rows, account_id) do
    %{
      bank_account_id: bank_id,
      transactions:
        Enum.map(rows, fn row ->
          %{
            transaction_id: row["id"],
            updated_at: row["updated_at"],
            account_id: account_id,
            transaction_type: "expense"
          }
        end)
    }
  end

  defp next_request do
    assert_receive {:provider, provider, request}, 10_000
    {provider, request}
  end

  defp next_result do
    {provider, request} = next_request()

    [%{"type" => "tool_result", "is_error" => false, "content" => content}] =
      List.last(request["messages"])["content"]

    {provider, Jason.decode!(content)}
  end

  defp batch_count(saved), do: (saved["result"] || saved)["categorized_count"]

  defp tool_call(provider, name, input, text \\ "") do
    events =
      text_events(text) ++
        [
          %{
            type: "content_block_start",
            index: 1,
            content_block: %{type: "tool_use", id: Ash.UUID.generate(), name: name, input: input}
          },
          %{type: "content_block_stop", index: 1}
        ] ++ stop_events("tool_use")

    send(provider, {:respond, events})
  end

  defp text_events(""), do: []

  defp text_events(text),
    do: [
      %{type: "content_block_start", index: 0, content_block: %{type: "text", text: ""}},
      %{type: "content_block_delta", index: 0, delta: %{type: "text_delta", text: text}},
      %{type: "content_block_stop", index: 0}
    ]

  defp stop_events(reason),
    do: [%{type: "message_delta", delta: %{stop_reason: reason}}, %{type: "message_stop"}]
end
