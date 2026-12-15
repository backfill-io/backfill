# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ChatPanelLiveTest do
  use BackfillWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Backfill.{Actor, Assistant, Tenants}
  alias Backfill.Assistant.Runtime
  alias Backfill.Domains.Assistant, as: Store
  alias Backfill.Domains.Inbox

  setup :register_and_log_in_user

  test "shared files appear once in history and in a collapsible conversation list", context do
    actor = Actor.new(context.user, context.tenant, context.tenant_user)
    {:ok, _} = Tenants.update_tenant(context.tenant, %{assistant_enabled: true}, actor: actor)

    conversation =
      Store.create_conversation!(
        %{tenant_id: context.tenant.id, title: "File review"},
        Assistant.opts(actor)
      )

    attachment = %{"id" => Ecto.UUID.generate(), "filename" => "statement.pdf"}

    for role <- [:user, :assistant, :user, :assistant] do
      Store.create_message!(
        %{
          tenant_id: context.tenant.id,
          conversation_id: conversation.id,
          role: role,
          text: "Review the statement",
          data: %{"attachments" => [attachment]}
        },
        Assistant.opts(actor)
      )
    end

    {:ok, panel, _} =
      live_isolated(context.conn, BackfillWeb.ChatPanelLive, session: get_session(context.conn))

    render_click(panel, "open")

    panel
    |> form("#assistant-history-form", %{"conversation_id" => conversation.id})
    |> render_change()

    assert has_element?(
             panel,
             "details#assistant-files:not([open]) summary",
             "Files in this conversation (1)"
           )

    assert has_element?(panel, "#assistant-files [data-conversation-attachment]", "statement.pdf")

    assert panel |> element("#assistant-messages [data-message-attachment]") |> render() =~
             "statement.pdf"

    second_attachment = %{"id" => Ecto.UUID.generate(), "filename" => "receipt.png"}

    message =
      Store.create_message!(
        %{
          tenant_id: context.tenant.id,
          conversation_id: conversation.id,
          role: :user,
          text: "Also check this receipt",
          data: %{"attachments" => [attachment, second_attachment]}
        },
        Assistant.opts(actor)
      )

    send(panel.pid, {:assistant_message, message})
    assert has_element?(panel, "#assistant-files summary", "Files in this conversation (2)")

    assert has_element?(
             panel,
             "#assistant-messages [data-message-attachment='#{second_attachment["id"]}']",
             "receipt.png"
           )

    assert panel
           |> element("#assistant-messages [data-message-attachment='#{attachment["id"]}']")
           |> render() =~ "statement.pdf"

    panel |> form("#assistant-history-form", %{"conversation_id" => ""}) |> render_change()
    refute has_element?(panel, "#assistant-files")
    refute has_element?(panel, "[data-message-attachment]")
  end

  test "launcher is icon-only and panel opens with persistent history", context do
    actor = Actor.new(context.user, context.tenant, context.tenant_user)
    {:ok, _} = Tenants.update_tenant(context.tenant, %{assistant_enabled: true}, actor: actor)
    conn = get(context.conn, "/inbox")
    assert html_response(conn, 200) =~ "id=\"assistant-host\""
    {:ok, page, _} = live(conn)
    assert has_element?(page, "#assistant-launcher[aria-label='Open chat']")

    {:ok, panel, _} =
      live_isolated(context.conn, BackfillWeb.ChatPanelLive, session: get_session(context.conn))

    render_click(panel, "open")
    assert has_element?(panel, "#assistant-panel:not(.hidden)")
    assert has_element?(panel, "#assistant-input")
    render_click(panel, "close")
    assert has_element?(panel, "#assistant-panel.hidden")
  end

  test "receipt context shows the same number as the record page", context do
    actor = Actor.new(context.user, context.tenant, context.tenant_user)
    {:ok, _} = Tenants.update_tenant(context.tenant, %{assistant_enabled: true}, actor: actor)

    receipt =
      Backfill.FinanceFixtures.create_sales_receipt!(
        %{
          tenant_id: context.tenant.id,
          source_system: "manual",
          source_id: "register-42",
          document_number: "SR-123",
          description: "In-store sale",
          total_amount: Decimal.new("40"),
          receipt_date: ~D[2026-07-28]
        },
        tenant: context.tenant.id
      )

    {:ok, panel, _} =
      live_isolated(context.conn, BackfillWeb.ChatPanelLive, session: get_session(context.conn))

    render_click(panel, "open")
    render_click(panel, "context", %{"type" => "sales_receipt", "id" => receipt.id})
    assert has_element?(panel, "#assistant-context", "SR-123")
  end

  test "history remains available after record context changes", context do
    actor = Actor.new(context.user, context.tenant, context.tenant_user)
    {:ok, _} = Tenants.update_tenant(context.tenant, %{assistant_enabled: true}, actor: actor)

    conversation =
      Store.create_conversation!(
        %{tenant_id: context.tenant.id, title: "Invoice review"},
        Assistant.opts(actor)
      )

    task =
      Inbox.create_task!(
        %{tenant_id: context.tenant.id, task_type: :document_review, title: "Invoice document"},
        Assistant.opts(actor)
      )

    {:ok, panel, _} =
      live_isolated(context.conn, BackfillWeb.ChatPanelLive, session: get_session(context.conn))

    render_click(panel, "open")
    assert has_element?(panel, "#assistant-history[name='conversation_id']")
    refute has_element?(panel, "#assistant-history-form [name='id']")

    panel
    |> form("#assistant-history-form", %{"conversation_id" => conversation.id})
    |> render_change()

    for selection <- [%{"type" => "inbox_task", "id" => task.id}, %{}] do
      render_click(panel, "context", selection)

      assert has_element?(
               panel,
               "#assistant-history option[value='#{conversation.id}'][selected]",
               "Invoice review"
             )
    end

    panel |> form("#assistant-history-form", %{"conversation_id" => ""}) |> render_change()
    assert has_element?(panel, "#assistant-history option[value=''][selected]", "New chat")
  end

  test "partial assistant text is visible before completion", context do
    actor = Actor.new(context.user, context.tenant, context.tenant_user)
    {:ok, _} = Tenants.update_tenant(context.tenant, %{assistant_enabled: true}, actor: actor)

    conversation =
      Store.create_conversation!(
        %{tenant_id: context.tenant.id, title: "Streaming"},
        Assistant.opts(actor)
      )

    message =
      Store.create_message!(
        %{
          tenant_id: context.tenant.id,
          conversation_id: conversation.id,
          role: :assistant,
          status: :running
        },
        Assistant.opts(actor)
      )

    {:ok, panel, _} =
      live_isolated(context.conn, BackfillWeb.ChatPanelLive, session: get_session(context.conn))

    render_click(panel, "open")

    panel
    |> form("#assistant-history-form", %{"conversation_id" => conversation.id})
    |> render_change()

    Phoenix.PubSub.broadcast(
      Backfill.PubSub,
      Runtime.topic(actor, conversation.id),
      {:assistant_message, %{message | text: "**First part**", status: :running}}
    )

    assert has_element?(panel, "#assistant-messages strong", "First part")
    assert has_element?(panel, "button[phx-click='stop']")

    Phoenix.PubSub.broadcast(
      Backfill.PubSub,
      Runtime.topic(actor, conversation.id),
      {:assistant_message, %{message | text: "**First part**, complete", status: :complete}}
    )

    assert has_element?(panel, "#assistant-messages", "First part, complete")
    refute has_element?(panel, "button[phx-click='stop']")
  end

  test "history renders safe assistant Markdown and keeps user text literal", context do
    actor = Actor.new(context.user, context.tenant, context.tenant_user)
    {:ok, _} = Tenants.update_tenant(context.tenant, %{assistant_enabled: true}, actor: actor)

    conversation =
      Store.create_conversation!(
        %{tenant_id: context.tenant.id, title: "Markdown"},
        Assistant.opts(actor)
      )

    for {role, text} <- [
          {:user, "**Keep this literal**"},
          {:assistant,
           """
           ## Journal entries

           **Federal** and *state* payments.

           - Debit expense
           - Credit checking

           1. Review the draft
           2. Post it

           | Account | Amount |
           | --- | --- |
           | Checking | $100 |

           `inline code`

           ```text
           <script>code example</script>
           ```

           [Review drafts](/inbox)

           <script>alert('unsafe')</script>
           <img src="x" onerror="alert('unsafe')" />
           [Unsafe](javascript:alert%281%29)
           """}
        ] do
      Store.create_message!(
        %{
          tenant_id: context.tenant.id,
          conversation_id: conversation.id,
          role: role,
          text: text,
          status: :complete
        },
        Assistant.opts(actor)
      )
    end

    {:ok, panel, _} =
      live_isolated(context.conn, BackfillWeb.ChatPanelLive, session: get_session(context.conn))

    render_click(panel, "open")

    panel
    |> form("#assistant-history-form", %{"conversation_id" => conversation.id})
    |> render_change()

    assert has_element?(
             panel,
             "#assistant-messages .whitespace-pre-wrap",
             "**Keep this literal**"
           )

    assert has_element?(panel, "#assistant-messages h2", "Journal entries")
    assert has_element?(panel, "#assistant-messages strong", "Federal")
    assert has_element?(panel, "#assistant-messages em", "state")
    assert has_element?(panel, "#assistant-messages ul li", "Debit expense")
    assert has_element?(panel, "#assistant-messages ol li", "Review the draft")
    assert has_element?(panel, "#assistant-messages table td", "Checking")
    assert has_element?(panel, "#assistant-messages code", "inline code")
    assert has_element?(panel, "#assistant-messages pre code", "<script>code example</script>")
    assert has_element?(panel, "#assistant-messages a[href='/inbox']", "Review drafts")
    refute has_element?(panel, "#assistant-messages script")
    refute has_element?(panel, "#assistant-messages [onerror]")
    refute has_element?(panel, "#assistant-messages a[href^='javascript:']")
  end

  test "history dropdown switches saved conversations and returns to new chat", context do
    actor = Actor.new(context.user, context.tenant, context.tenant_user)
    {:ok, _} = Tenants.update_tenant(context.tenant, %{assistant_enabled: true}, actor: actor)

    conversations =
      for title <- ["Federal taxes", "State taxes"] do
        conversation =
          Store.create_conversation!(
            %{tenant_id: context.tenant.id, title: title},
            Assistant.opts(actor)
          )

        Store.create_message!(
          %{
            tenant_id: context.tenant.id,
            conversation_id: conversation.id,
            role: :assistant,
            text: "Draft for #{title}",
            status: :complete
          },
          Assistant.opts(actor)
        )

        conversation
      end

    {:ok, panel, _} =
      live_isolated(context.conn, BackfillWeb.ChatPanelLive, session: get_session(context.conn))

    render_click(panel, "open")
    assert has_element?(panel, "#assistant-empty")

    for conversation <- conversations do
      panel
      |> form("#assistant-history-form", %{"conversation_id" => conversation.id})
      |> render_change()

      refute has_element?(panel, "#assistant-empty")

      assert has_element?(
               panel,
               "#assistant-messages article:only-child",
               "Draft for #{conversation.title}"
             )

      assert has_element?(
               panel,
               "#assistant-history option[value='#{conversation.id}'][selected]"
             )
    end

    panel |> form("#assistant-history-form", %{"conversation_id" => ""}) |> render_change()

    assert has_element?(panel, "#assistant-empty")
    assert has_element?(panel, "#assistant-history option[value=''][selected]")
    refute has_element?(panel, "#assistant-messages article")

    conversation = hd(conversations)

    panel
    |> form("#assistant-history-form", %{"conversation_id" => conversation.id})
    |> render_change()

    refute has_element?(panel, "#assistant-empty")

    assert has_element?(
             panel,
             "#assistant-messages article:only-child",
             "Draft for #{conversation.title}"
           )
  end

  test "disabled assistant explains how to enable it", %{conn: conn} do
    {:ok, panel, _} = live_isolated(conn, BackfillWeb.ChatPanelLive, session: get_session(conn))
    render_click(panel, "open")
    assert has_element?(panel, "#assistant-error", "administrator")
  end
end
