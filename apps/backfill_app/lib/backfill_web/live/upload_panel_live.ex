# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.UploadPanelLive do
  @moduledoc """
  Global upload panel LiveView for document uploads and extraction progress.

  Rendered with `sticky: true` in root.html.heex to persist across page navigation.
  Shows a floating bottom-right progress panel during document upload and extraction.
  """
  use BackfillWeb, :live_view

  on_mount({BackfillWeb.Live.StickyAuth, "finance:write"})

  alias Backfill.AnthropicClient
  alias Backfill.Uploads
  alias Backfill.Workers.DocumentExtractionWorker
  alias BackfillWeb.Live.StickyAuth
  alias Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns.tenant

    if tenant && connected?(socket) do
      Phoenix.PubSub.subscribe(Backfill.PubSub, "inbox:#{tenant.id}")
    end

    {:ok,
     socket
     |> assign(:tenant, tenant)
     |> assign(:extractions, %{})
     |> assign(:panel_visible, true)
     |> assign(:document_type_hint, nil)
     |> assign(:extraction_error, nil)
     |> assign(:scan_requested, false)
     |> allow_upload(:document,
       accept: ~w(.pdf .png .jpg .jpeg),
       max_entries: 5,
       max_file_size: 25_000_000,
       auto_upload: true,
       progress: &handle_progress/3
     ), layout: false}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="upload-panel" phx-hook="UploadPanel">
      <section :if={@scan_requested} id="scan-prompt" aria-labelledby="scan-prompt-title" class="fixed bottom-4 right-4 z-50 max-w-sm rounded-lg border border-neutral bg-base-100 p-4 shadow-xl">
        <h2 id="scan-prompt-title" class="font-semibold">Scan documents</h2>
        <p class="mt-2 text-sm">Backfill sends the entire PDFs and images you select to Anthropic to extract financial data. You can enter the documents manually instead.</p>
        <div class="mt-4 flex gap-2">
          <button id="choose-scan-documents" type="button" phx-click={JS.dispatch("phx:choose-scan-files")} class="btn btn-primary btn-sm">Choose documents</button>
          <button id="cancel-scan" type="button" phx-click="cancel_scan" class="btn btn-ghost btn-sm">Cancel</button>
        </div>
      </section>
      <div :if={@extraction_error} id="scan-unavailable" role="alert" class="fixed bottom-4 right-4 z-40 max-w-sm rounded-lg border border-neutral bg-base-100 p-4 shadow-xl">
        <p>{@extraction_error}</p>
        <button type="button" phx-click="dismiss_all" class="btn btn-ghost btn-sm mt-2">Dismiss</button>
      </div>
      <%!-- The prompt's Choose documents button opens this from a fresh user click. --%>
      <form id="document-upload-form" phx-change="validate_upload" class="hidden">
        <.live_file_input upload={@uploads.document} />
      </form>

      <%!-- Extraction progress panel --%>
      <%= if @panel_visible && map_size(@extractions) > 0 do %>
        <div class="fixed bottom-4 right-4 z-40 w-80 rounded-lg border border-neutral/50 bg-base-100 shadow-xl">
          <div class="flex items-center justify-between px-4 py-2.5 border-b border-neutral/30">
            <span class="text-sm font-medium text-base-content">Uploads</span>
            <button
              type="button"
              phx-click="dismiss_all"
              class="text-base-content/40 hover:text-base-content transition-colors"
              title="Close all"
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>
          <div class="divide-y divide-neutral/20">
            <%= for {upload_id, extraction} <- @extractions do %>
              <div class="flex items-center gap-3 px-4 py-2.5" id={"extraction-#{upload_id}"}>
                <.extraction_icon status={extraction.status} />
                <span class="flex-1 text-sm text-base-content truncate">
                  {extraction.filename}
                </span>
                <%= if extraction.status == :complete && extraction[:task_id] do %>
                  <.link
                    navigate={~p"/inbox/#{extraction.task_id}"}
                    class="text-xs text-primary hover:underline whitespace-nowrap"
                  >
                    View in Inbox
                  </.link>
                <% else %>
                  <span class={[
                    "text-xs",
                    extraction.status in [:uploading, :extracting] && "text-base-content/50",
                    extraction.status == :complete && "text-success",
                    extraction.status == :failed && "text-error"
                  ]}>
                    <.extraction_label status={extraction.status} />
                  </span>
                <% end %>
              </div>
            <% end %>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  defp extraction_icon(%{status: :uploading} = assigns) do
    ~H"""
    <.icon name="hero-arrow-up-tray" class="size-4 text-base-content/50" />
    """
  end

  defp extraction_icon(%{status: :extracting} = assigns) do
    ~H"""
    <.icon name="hero-arrow-path" class="size-4 text-base-content/50 animate-spin" />
    """
  end

  defp extraction_icon(%{status: :complete} = assigns) do
    ~H"""
    <.icon name="hero-check-circle" class="size-4 text-success" />
    """
  end

  defp extraction_icon(%{status: :failed} = assigns) do
    ~H"""
    <.icon name="hero-x-circle" class="size-4 text-error" />
    """
  end

  defp extraction_label(%{status: :uploading} = assigns) do
    ~H"""
    Uploading...
    """
  end

  defp extraction_label(%{status: :extracting} = assigns) do
    ~H"""
    Extracting...
    """
  end

  defp extraction_label(%{status: :complete} = assigns) do
    ~H"""
    Done
    """
  end

  defp extraction_label(%{status: :failed} = assigns) do
    ~H"""
    Failed
    """
  end

  # Events

  @impl true
  def handle_event("request_scan", params, socket) do
    available = AnthropicClient.configured?()

    socket =
      assign(socket,
        document_type_hint: params["document_type_hint"],
        scan_requested: available,
        extraction_error:
          if(available,
            do: nil,
            else:
              "Document scanning is unavailable because the AI provider is not configured. You can enter documents manually."
          )
      )

    {:reply, %{available: available}, socket}
  end

  def handle_event("cancel_scan", _params, socket) do
    {:noreply, assign(socket, scan_requested: false, document_type_hint: nil)}
  end

  def handle_event("validate_upload", _params, socket) do
    upload = socket.assigns.uploads.document

    extractions =
      case upload.errors do
        [] ->
          upload.entries
          |> Enum.filter(& &1.valid?)
          |> Enum.reduce(socket.assigns.extractions, fn entry, acc ->
            put_uploading_extraction(acc, entry)
          end)

        _errors ->
          socket.assigns.extractions
      end

    {:noreply, assign(socket, extractions: extractions, scan_requested: false)}
  end

  @impl true
  def handle_event("dismiss_all", _params, socket) do
    {:noreply, assign(socket, extractions: %{}, extraction_error: nil, scan_requested: false)}
  end

  @impl true
  def handle_event("set_document_type_hint", %{"document_type_hint" => hint}, socket) do
    {:noreply, assign(socket, :document_type_hint, hint)}
  end

  # Upload progress callback
  defp handle_progress(:document, entry, socket) do
    case StickyAuth.refresh(socket) do
      {:ok, socket} -> handle_authorized_progress(entry, socket)
      {:error, socket} -> {:noreply, socket}
    end
  end

  defp handle_authorized_progress(entry, socket) do
    if AnthropicClient.configured?() do
      handle_configured_progress(entry, socket)
    else
      {:noreply,
       socket
       |> cancel_upload(:document, entry.ref)
       |> assign(
         :extraction_error,
         "Document scanning is unavailable because the AI provider is not configured. You can enter documents manually."
       )}
    end
  end

  defp handle_configured_progress(entry, socket) do
    if entry.done?,
      do: consume_completed_document_upload(socket, entry),
      else:
        {:noreply,
         assign(socket, :extractions, put_uploading_extraction(socket.assigns.extractions, entry))}
  end

  defp consume_completed_document_upload(socket, entry) do
    process_document_upload(socket, socket.assigns.tenant, entry)
  end

  # The path is supplied by LiveView's consume_uploaded_entry/3 callback.
  # sobelow_skip ["Traversal.FileModule"]
  defp process_document_upload(socket, tenant, entry) do
    consumed =
      LiveView.consume_uploaded_entry(socket, entry, fn %{path: path} ->
        blob = File.read!(path)

        upload =
          Uploads.create_session!(
            tenant,
            %{
              filename: entry.client_name,
              content_type: entry.client_type,
              meta: %{"upload_type" => "document_extraction"}
            },
            actor: socket.assigns[:actor]
          )

        upload = Uploads.store_blob!(tenant, upload, blob, actor: socket.assigns[:actor])
        queued? = enqueue_document_extraction(socket, tenant, upload)

        {:ok, %{upload_id: upload.id, filename: entry.client_name, queued?: queued?}}
      end)

    extractions =
      socket.assigns.extractions
      |> Map.delete(upload_entry_key(entry))
      |> Map.put(consumed.upload_id, %{
        filename: consumed.filename,
        status: if(consumed.queued?, do: :extracting, else: :failed),
        started_at: System.monotonic_time()
      })

    {:noreply,
     socket
     |> assign(:extractions, extractions)
     |> assign(:document_type_hint, nil)}
  end

  defp enqueue_document_extraction(socket, tenant, upload) do
    job_args =
      case socket.assigns.document_type_hint do
        nil -> %{upload_id: upload.id, tenant_id: tenant.id}
        hint -> %{upload_id: upload.id, tenant_id: tenant.id, document_type_hint: hint}
      end

    if AnthropicClient.configured?() do
      job_args
      |> DocumentExtractionWorker.new(meta: %{tenant_id: tenant.id})
      |> Oban.insert!()

      true
    else
      false
    end
  end

  defp put_uploading_extraction(extractions, entry) do
    Map.update(extractions, upload_entry_key(entry), uploading_extraction(entry), fn
      %{status: :uploading} = extraction -> %{extraction | progress: entry.progress}
      extraction -> extraction
    end)
  end

  defp uploading_extraction(entry) do
    %{
      filename: entry.client_name,
      status: :uploading,
      progress: entry.progress,
      started_at: System.monotonic_time()
    }
  end

  defp upload_entry_key(entry), do: "entry-#{entry.ref}"

  # PubSub handlers

  @impl true
  def handle_info({:task_created, task}, socket) do
    upload_id =
      get_in(task.metadata, ["upload_id"]) || (is_map(task.metadata) && task.metadata[:upload_id])

    if upload_id && Map.has_key?(socket.assigns.extractions, upload_id) do
      status =
        if task.metadata["extraction_failed"] do
          :failed
        else
          :complete
        end

      extractions =
        socket.assigns.extractions
        |> put_in([upload_id, :status], status)
        |> put_in([upload_id, :task_id], task.id)

      socket = assign(socket, :extractions, extractions)

      # Auto-dismiss completed extractions after 8 seconds (longer to allow clicking link)
      if status == :complete do
        Process.send_after(self(), {:dismiss_extraction, upload_id}, 8_000)
      end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:dismiss_extraction, upload_id}, socket) do
    extractions = Map.delete(socket.assigns.extractions, upload_id)
    {:noreply, assign(socket, :extractions, extractions)}
  end

  # Ignore other inbox PubSub messages
  @impl true
  def handle_info({:inbox_updated, _}, socket), do: {:noreply, socket}
end
