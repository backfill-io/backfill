# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ChatPanelLive do
  alias Backfill.Assistant.Attachments
  alias Backfill.Domains.Ledger
  @moduledoc "Authenticated full-height assistant panel, sticky across app navigation."
  use BackfillWeb, :live_view
  on_mount(BackfillWeb.Assistant.Auth)
  alias Backfill.Assistant
  alias Backfill.Assistant.{Commands, Runtime}
  alias Backfill.Domains.Assistant, as: Store
  alias BackfillWeb.AssistantCards

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:open, false)
     |> assign(:conversation, nil)
     |> assign(:history, [])
     |> assign(:selection, nil)
     |> assign(:context_label, nil)
     |> assign(:proposals, %{})
     |> assign(:proposal_messages, %{})
     |> assign(:accounts, %{})
     |> assign(:attachments, [])
     |> assign(:attachment_owners, %{})
     |> assign(:running, false)
     |> assign(:error, nil)
     |> assign(:empty, true)
     |> assign(:form, to_form(%{"text" => ""}, as: :chat))
     |> stream(:messages, [])
     |> allow_upload(:attachment,
       accept: ~w(.pdf .png .jpg .jpeg),
       max_entries: 5,
       max_file_size: 25_000_000
     ), layout: false}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="assistant-host" phx-hook="AssistantPanel" data-open={to_string(@open)}>
      <aside id="assistant-panel" aria-label="AI chat" class={["assistant-panel bg-base-100 border-l border-base-300", !@open && "hidden"]}>
        <div class="assistant-resizer" role="separator" aria-label="Resize chat" aria-orientation="vertical" tabindex="0"></div>
        <header id="assistant-header" class="grid grid-cols-[minmax(0,1fr)_auto_auto] items-center gap-2 px-5 h-16 shrink-0 border-b border-base-200">
          <.form for={to_form(%{})} id="assistant-history-form" phx-change="choose_conversation" class="min-w-0 w-full">
            <select id="assistant-history" aria-label="Conversation history" name="conversation_id" class="select select-ghost block min-w-0 w-full text-sm font-medium">
              <option value="" selected={is_nil(@conversation)}>New chat</option>
              <option :for={conversation <- @history} value={conversation.id} selected={@conversation && @conversation.id == conversation.id}>{conversation.title}</option>
            </select>
          </.form>
          <button type="button" phx-click="new_chat" aria-label="New chat" title="New chat" class="btn btn-sm btn-ghost btn-square"><.icon name="hero-chat-bubble-left-ellipsis" class="size-5" /></button>
          <button type="button" phx-click="close" aria-label="Close chat" title="Close chat" class="btn btn-sm btn-ghost btn-square"><.icon name="hero-chevron-double-right" class="size-5" /></button>
        </header>
        <div :if={@context_label} id="assistant-context" class="flex items-center justify-between gap-2 px-5 py-2 text-xs border-b border-base-200">
          <span class="truncate">Context: {@context_label}</span>
          <button type="button" phx-click="detach_context" aria-label="Detach context"><.icon name="hero-x-mark" class="size-4" /></button>
        </div>
        <div id="assistant-scroll" class="min-h-0 flex-1 overflow-y-auto px-5 py-4">
          <div :if={@empty} id="assistant-empty" class="flex min-h-full flex-col justify-end pb-5 gap-3">
            <.icon name="hero-chat-bubble-left-right" class="size-8 text-base-content/70" />
            <h2 class="text-xl font-semibold">Your accounting assistant</h2>
            <p class="text-sm text-base-content/60">Categorize pending bank transactions, review your inbox, or turn your notes into a draft.</p>
            <button :for={prompt <- ["What needs attention in my Finance Inbox?", "Categorize pending transactions for a bank account", "Suggest a category for this transaction", "Help me draft a journal entry", "Create an invoice", "Record an invoice payment"]}
              type="button" phx-click="starter" phx-value-text={prompt} class="text-left text-sm py-1 hover:text-primary">{prompt}</button>
          </div>
          <div id="assistant-messages" phx-update="stream" class="space-y-5">
            <article :for={{dom_id, message} <- @streams.messages} id={dom_id} class="space-y-2">
              <div class="text-xs font-medium text-base-content/50">{if message.role == :user, do: "You", else: "Backfill"}</div>
              <%= if message.role == :assistant do %>
                <div class="chat-markdown text-sm leading-relaxed break-words overflow-x-auto">
                  {assistant_markdown(message.text)}
                </div>
              <% else %>
                <div class="whitespace-pre-wrap text-sm leading-relaxed break-words">{message.text}</div>
              <% end %>
              <div :if={message.role == :user} class="flex flex-wrap gap-2">
                <span :for={attachment <- message.data["attachments"] || []}
                  :if={@attachment_owners[attachment["id"]] == message.id}
                  data-message-attachment={attachment["id"]}
                  class="inline-flex min-w-0 max-w-full items-center gap-1.5 rounded-lg border border-base-300 px-2 py-1 text-xs text-base-content/60">
                  <.icon name="hero-paper-clip" class="size-3 shrink-0" />
                  <span class="truncate" title={attachment["filename"]}>{attachment["filename"]}</span>
                </span>
              </div>
              <%= for card <- message.data["cards"] || [] do %>
                <AssistantCards.card :if={@proposals[get_in(card, ["result", "proposal_id"])]}
                  proposal={@proposals[get_in(card, ["result", "proposal_id"])]} accounts={@accounts} />
                <.link :for={item <- get_in(card, ["result", "inbox_items"]) || []} navigate={~p"/inbox?#{[id: item["id"]]}"}
                  class="block border border-base-300 rounded-lg px-3 py-2 text-sm hover:bg-base-200">
                  <span class="font-medium">{item["title"]}</span>
                  <span :if={item["description"]} class="block text-xs text-base-content/60 truncate">{item["description"]}</span>
                </.link>
                <div :for={invoice <- get_in(card, ["result", "invoices"]) || []} class="border border-base-300 rounded-lg p-3 text-sm">
                  <button type="button" phx-click="pick_invoice" phx-value-id={invoice["id"]} class="w-full text-left">
                    <span class="font-medium">{invoice["document_number"]} · {invoice["customer_name"]}</span><br />
                    <span class="text-xs">{invoice["currency"]} {invoice["balance_due"]} remaining · {invoice["document_date"]}</span>
                  </button>
                </div>
              <% end %>
              <p :if={message.status == :interrupted or (message.status == :running and !@running)} class="text-xs text-warning">Response interrupted.</p>
              <button :if={message.role == :assistant and !@running and message.status in [:interrupted, :running]}
                type="button" phx-click="retry" phx-value-id={message.id} class="btn btn-xs btn-ghost">Retry</button>
            </article>
          </div>
        </div>
        <div class="shrink-0 p-4 pb-[max(1rem,env(safe-area-inset-bottom))]">
          <details :if={@attachments != []} id="assistant-files" class="mb-3 rounded-lg border border-base-300 text-xs">
            <summary class="cursor-pointer px-3 py-2 text-base-content/70">
              Files in this conversation ({length(@attachments)})
            </summary>
            <ul class="max-h-32 overflow-y-auto border-t border-base-200 px-3 py-2 space-y-2">
              <li :for={attachment <- @attachments} data-conversation-attachment={attachment["id"]} class="flex min-w-0 items-center gap-2">
                <.icon name="hero-paper-clip" class="size-4 shrink-0 text-base-content/50" />
                <span class="truncate" title={attachment["filename"]}>{attachment["filename"]}</span>
              </li>
            </ul>
          </details>
          <p :if={@error} id="assistant-error" role="alert" class="text-sm text-error mb-2">{@error}</p>
          <p :if={@running} role="status" class="text-xs text-base-content/60 mb-2">Working…</p>
          <.form for={@form} id="assistant-composer" phx-submit="send" phx-change="validate" phx-drop-target={@uploads.attachment.ref}
            class="rounded-2xl border border-base-300 p-3 shadow-sm">
            <textarea id="assistant-input" name="chat[text]" rows="3" maxlength="16000" placeholder="Ask about your books…"
              class="w-full resize-none bg-transparent border-0 text-sm focus:outline-none" aria-label="Message">{@form[:text].value}</textarea>
            <div :for={entry <- @uploads.attachment.entries} class="text-xs py-1">
              {entry.client_name} · {entry.progress}%
              <button type="button" phx-click="cancel_upload" phx-value-ref={entry.ref} aria-label={"Remove #{entry.client_name}"}>×</button>
              <span :for={error <- upload_errors(@uploads.attachment, entry)} class="text-error">{to_string(error)}</span>
            </div>
            <div class="flex items-center justify-between">
              <label class="cursor-pointer btn btn-sm btn-ghost btn-square" title="Attach PDF or image">
                <.icon name="hero-plus" class="size-5" /><span class="sr-only">Attach PDF or image</span>
                <.live_file_input upload={@uploads.attachment} class="sr-only" />
              </label>
              <button :if={@running} type="button" phx-click="stop" class="btn btn-sm btn-ghost">Stop</button>
              <button :if={!@running} id="assistant-send" type="submit" aria-label="Send message" title="Send message" class="btn btn-sm btn-primary btn-circle"><.icon name="hero-arrow-up" class="size-5" /></button>
            </div>
          </.form>
        </div>
      </aside>
    </div>
    """
  end

  @impl true
  def handle_event("open", _, socket) do
    socket = assign(socket, :open, true)

    with {:ok, actor} <- Assistant.enabled_actor(socket.assigns.actor),
         {:ok, history} <- Assistant.history(actor),
         {:ok, accounts} <- Ledger.list_canonical_accounts(Assistant.opts(actor)) do
      socket =
        socket
        |> assign(:actor, actor)
        |> assign(:history, history)
        |> assign(:accounts, Map.new(accounts, &{&1.id, &1.name}))
        |> assign(:error, nil)

      {:noreply, socket}
    else
      {:error, error} -> {:noreply, assign(socket, :error, Assistant.error_message(error))}
    end
  end

  def handle_event("close", _, socket), do: {:noreply, assign(socket, :open, false)}

  def handle_event("validate", %{"chat" => params}, socket),
    do: {:noreply, assign(socket, :form, to_form(params, as: :chat))}

  def handle_event("validate", _, socket), do: {:noreply, socket}

  def handle_event("starter", %{"text" => text}, socket),
    do: {:noreply, assign(socket, :form, to_form(%{"text" => text}, as: :chat))}

  def handle_event("detach_context", _, socket),
    do: {:noreply, socket |> assign(:selection, nil) |> assign(:context_label, nil)}

  def handle_event("cancel_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :attachment, ref)}

  def handle_event("retry", %{"id" => id}, socket) do
    case Runtime.retry(socket.assigns.actor, id) do
      {:ok, _} -> {:noreply, assign(socket, :running, true)}
      {:error, error} -> {:noreply, assign(socket, :error, Assistant.error_message(error))}
    end
  end

  def handle_event("stop", _, socket) do
    if socket.assigns.conversation,
      do: Runtime.stop(socket.assigns.actor, socket.assigns.conversation.id)

    {:noreply, socket}
  end

  def handle_event("context", selection, socket) do
    case Assistant.selected_record(socket.assigns.actor, selection) do
      {:ok, nil} ->
        {:noreply, socket |> assign(:selection, nil) |> assign(:context_label, nil)}

      {:ok, record} ->
        label =
          Enum.find_value(
            [
              :merchant_name,
              :description,
              :document_number,
              :title,
              :name,
              :display_name,
              :entry_number,
              :memo
            ],
            &Map.get(record, &1)
          ) ||
            case record[:type] do
              "payment" -> "Payment · #{record[:source_id] || record.id}"
              _ -> record[:source_id] || record.id
            end

        {:noreply, socket |> assign(:selection, selection) |> assign(:context_label, label)}

      _ ->
        {:noreply, socket |> assign(:selection, nil) |> assign(:context_label, nil)}
    end
  end

  def handle_event("new_chat", _, socket), do: {:noreply, select_conversation(socket, nil)}

  def handle_event("choose_conversation", %{"conversation_id" => ""}, socket),
    do: {:noreply, select_conversation(socket, nil)}

  def handle_event("choose_conversation", %{"conversation_id" => id}, socket) do
    case Store.get_conversation(id, Assistant.opts(socket.assigns.actor)) do
      {:ok, conversation} -> {:noreply, select_conversation(socket, conversation)}
      _ -> {:noreply, assign(socket, :error, "Conversation unavailable.")}
    end
  end

  def handle_event("pick_invoice", %{"id" => id}, socket) do
    case Assistant.selected_record(socket.assigns.actor, %{"type" => "invoice", "id" => id}) do
      {:ok, record} ->
        {:noreply,
         socket
         |> assign(:selection, %{"type" => "invoice", "id" => id})
         |> assign(:context_label, record.document_number || id)
         |> assign(
           :form,
           to_form(%{"text" => "Record a payment for invoice #{record.document_number || id}."},
             as: :chat
           )
         )}

      _ ->
        {:noreply, assign(socket, :error, "Invoice unavailable.")}
    end
  end

  def handle_event("send", %{"chat" => %{"text" => text}}, socket) do
    if socket.assigns.running or String.trim(text) == "" do
      {:noreply, socket}
    else
      send_turn(socket, text)
    end
  end

  def handle_event("approve_proposal", %{"id" => id, "digest" => digest}, socket) do
    case Commands.approve(socket.assigns.actor, id, digest) do
      {:ok, proposal} ->
        {:noreply, refresh_proposal(socket, proposal)}

      {:error, reason} ->
        {:noreply, assign(socket, :error, Assistant.error_message(reason))}
    end
  end

  def handle_event("use_category", %{"id" => id}, socket) do
    with {:ok, proposal} <- Store.get_proposal(id, Assistant.opts(socket.assigns.actor)),
         true <- proposal.kind == :category,
         true <-
           socket.assigns.selection == %{
             "type" => "bank_transaction",
             "id" => proposal.payload["transaction_id"]
           },
         {:ok, _field} <- Assistant.category_account_field(socket.assigns.actor, proposal.payload) do
      {:noreply,
       push_event(
         assign(socket, :error, nil),
         "assistant-category",
         Map.put(proposal.payload, "transaction_digest", proposal.result["transaction_digest"])
       )}
    else
      {:error, reason} when is_binary(reason) ->
        {:noreply, assign(socket, :error, reason)}

      _ ->
        {:noreply,
         assign(
           socket,
           :error,
           "Open the original pending transaction before using this category."
         )}
    end
  end

  @impl true
  def handle_info({:assistant_message, message}, socket) do
    if socket.assigns.conversation && message.conversation_id == socket.assigns.conversation.id do
      socket =
        socket
        |> assign(:running, message.status == :running)
        |> assign(:empty, false)
        |> track_attachments(message)
        |> stream_insert(:messages, message)
        |> load_proposals(message)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:assistant_proposal_changed, conversation_id, id}, socket) do
    if socket.assigns.conversation && socket.assigns.conversation.id == conversation_id do
      case Store.get_proposal(id, Assistant.opts(socket.assigns.actor)) do
        {:ok, proposal} -> {:noreply, refresh_proposal(socket, proposal)}
        _ -> {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info({:assistant_error, message}, socket),
    do: {:noreply, socket |> assign(:running, false) |> assign(:error, message)}

  def handle_info(_, socket), do: {:noreply, socket}

  # Only the Markdown allowlist sanitizer's output is passed to raw/1.
  # sobelow_skip ["XSS.Raw"]
  defp assistant_markdown(text) do
    (text || "")
    |> MDEx.to_html!(extension: [table: true, strikethrough: true])
    |> HtmlSanitizeEx.markdown_html()
    |> raw()
  end

  defp send_turn(socket, text) do
    actor = socket.assigns.actor

    with {:ok, actor} <- Assistant.enabled_actor(actor),
         {:ok, conversation} <- conversation(socket, actor, text) do
      attachments =
        consume_uploaded_entries(socket, :attachment, fn %{path: path}, entry ->
          {:ok, Attachments.store(actor, path, entry.client_name)}
        end)

      case Enum.find(attachments, &match?({:error, _}, &1)) do
        {:error, reason} ->
          {:noreply, assign(socket, :error, Assistant.error_message(reason))}

        nil ->
          attachments = Enum.map(attachments, &elem(&1, 1))
          socket = select_conversation(socket, conversation)

          start_turn(socket, actor, conversation, text, attachments)
      end
    else
      {:error, reason} -> {:noreply, assign(socket, :error, Assistant.error_message(reason))}
    end
  end

  defp start_turn(socket, actor, conversation, text, attachments) do
    case Runtime.start(actor, conversation.id, text, socket.assigns.selection, attachments) do
      {:ok, _pid} ->
        {:ok, history} = Assistant.history(actor)

        {:noreply,
         socket
         |> assign(:running, true)
         |> assign(:empty, false)
         |> assign(:error, nil)
         |> assign(:history, history)
         |> assign(:form, to_form(%{"text" => ""}, as: :chat))}

      {:error, reason} ->
        {:noreply, assign(socket, :error, Assistant.error_message(reason))}
    end
  end

  defp conversation(%{assigns: %{conversation: nil}}, actor, text),
    do:
      Store.create_conversation(
        %{tenant_id: actor.tenant.id, title: String.slice(text, 0, 100)},
        Assistant.opts(actor)
      )

  defp conversation(socket, _actor, _text), do: {:ok, socket.assigns.conversation}

  defp select_conversation(socket, conversation) do
    actor = socket.assigns.actor

    if socket.assigns.conversation do
      Phoenix.PubSub.unsubscribe(
        Backfill.PubSub,
        Runtime.topic(actor, socket.assigns.conversation.id)
      )

      Phoenix.PubSub.unsubscribe(
        Backfill.PubSub,
        Runtime.proposal_topic(actor, socket.assigns.conversation.id)
      )
    end

    socket =
      socket
      |> assign(:conversation, conversation)
      |> assign(:proposals, %{})
      |> assign(:proposal_messages, %{})
      |> assign(:attachments, [])
      |> assign(:attachment_owners, %{})
      |> assign(:error, nil)

    if conversation do
      Phoenix.PubSub.subscribe(Backfill.PubSub, Runtime.topic(actor, conversation.id))
      Phoenix.PubSub.subscribe(Backfill.PubSub, Runtime.proposal_topic(actor, conversation.id))
      {:ok, messages} = Assistant.messages(actor, conversation.id)

      socket =
        Enum.reduce(messages, socket, &track_attachments(&2, &1))
        |> stream(:messages, messages, reset: true)
        |> assign(:empty, messages == [])
        |> assign(:running, Runtime.active?(conversation.id))

      Enum.reduce(messages, socket, &load_proposals(&2, &1))
    else
      socket
      |> stream(:messages, [], reset: true)
      |> assign(:empty, true)
      |> assign(:running, false)
    end
  end

  defp track_attachments(socket, message) do
    attachments = message.data["attachments"] || []

    owners =
      if message.role == :user do
        Enum.reduce(attachments, socket.assigns.attachment_owners, fn attachment, owners ->
          Map.put_new(owners, attachment["id"], message.id)
        end)
      else
        socket.assigns.attachment_owners
      end

    socket
    |> assign(:attachment_owners, owners)
    |> assign(:attachments, Enum.uniq_by(socket.assigns.attachments ++ attachments, & &1["id"]))
  end

  defp load_proposals(socket, message) do
    # Streams discard their items after rendering. Retain only card-bearing messages
    # so proposal changes can redraw them without losing in-flight streamed text.
    socket =
      if (message.data["cards"] || []) != [] do
        assign(
          socket,
          :proposal_messages,
          Map.put(socket.assigns.proposal_messages, message.id, message)
        )
      else
        socket
      end

    Enum.reduce(message.data["cards"] || [], socket, fn card, acc ->
      id = get_in(card, ["result", "proposal_id"])

      load_proposal(socket, acc, id)
    end)
  end

  defp load_proposal(_socket, acc, nil), do: acc

  defp load_proposal(socket, acc, id) do
    if Map.has_key?(acc.assigns.proposals, id) do
      acc
    else
      case Store.get_proposal(id, Assistant.opts(socket.assigns.actor)) do
        {:ok, proposal} -> assign(acc, :proposals, Map.put(acc.assigns.proposals, id, proposal))
        _ -> acc
      end
    end
  end

  defp refresh_proposal(socket, proposal) do
    socket = assign(socket, :proposals, Map.put(socket.assigns.proposals, proposal.id, proposal))

    Enum.reduce(socket.assigns.proposal_messages, socket, fn {_id, message}, acc ->
      if Enum.any?(
           message.data["cards"] || [],
           &(get_in(&1, ["result", "proposal_id"]) == proposal.id)
         ) do
        stream_insert(acc, :messages, message)
      else
        acc
      end
    end)
  end
end
