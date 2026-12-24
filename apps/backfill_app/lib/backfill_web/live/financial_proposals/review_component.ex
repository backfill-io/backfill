# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.FinancialProposals.ReviewComponent do
  @moduledoc "Shared proposal editor and approval controls for review surfaces."
  use BackfillWeb, :live_component

  alias Backfill.Domains.Ledger
  alias Backfill.FinancialProposals
  alias BackfillWeb.FinancialProposals.{Cards, Details}
  alias BackfillWeb.Helpers.DimensionLoader

  defguardp editable_journal?(proposal, batch_only)
            when proposal.kind == :journal_entry and proposal.status == :draft and not batch_only

  @impl true
  def update(%{selection: {event, %{id: value, transaction_id: index}}}, socket)
      when editable_journal?(socket.assigns.proposal, socket.assigns.batch_only) do
    lines =
      case line_index(index) do
        nil ->
          socket.assigns.form.params["lines"]

        index ->
          List.update_at(
            socket.assigns.form.params["lines"],
            index,
            &update_line_selection(&1, event, value)
          )
      end

    {:ok,
     assign(
       socket,
       :form,
       to_form(Map.put(socket.assigns.form.params, "lines", lines), as: :entry)
     )}
  end

  def update(%{selection: _}, socket), do: {:ok, socket}

  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:classes, fn -> [] end)
      |> assign_new(:locations, fn -> [] end)
      |> assign_new(:proposal, fn -> nil end)
      |> assign_new(:accounts, fn -> [] end)
      |> assign_new(:error, fn -> nil end)
      |> assign_new(:form, fn -> to_form(%{}, as: :entry) end)

    if connected?(socket) and is_nil(socket.assigns.proposal) do
      with {:ok, proposal} <- FinancialProposals.get(assigns.actor, assigns.proposal_id),
           {:ok, accounts} <-
             Ledger.list_canonical_accounts(FinancialProposals.opts(assigns.actor)) do
        {classes, locations} =
          DimensionLoader.load_classes_and_locations(assigns.actor.tenant,
            actor: assigns.actor
          )

        {:ok,
         socket
         |> assign(:classes, classes)
         |> assign(:locations, locations)
         |> assign(:proposal, proposal)
         |> assign(
           :batch_only,
           proposal.status == :draft and
             FinancialProposals.batch_review_required?(assigns.actor, [proposal])
         )
         |> assign(:accounts, accounts)
         |> assign(:form, to_form(proposal.payload, as: :entry))}
      else
        _ -> {:ok, assign(socket, :error, "Proposal unavailable.")}
      end
    else
      {:ok, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="min-w-0">
      <p :if={@error} role="alert" class="px-6 py-4 text-sm text-error">{@error}</p>
      <%= if @proposal do %>
        <%= if editable_journal?(@proposal, @batch_only) do %>
          <BackfillWeb.LedgerExplorerLive.Views.entry_inline_form
            panel_mode={:edit} form_id="journal-draft-editor" event_target={@myself}
            select_recipient={{__MODULE__, @id}} recover_event="validate_form"
            tenant={%{@actor.tenant | functional_currency: @proposal.payload["currency"]}}
            form_data={Map.put_new(@form.params, "post_mode", "draft")}
            form_lines={Enum.map(@form.params["lines"], &Map.put(&1, "memo", &1["description"] || ""))}
            form_errors={%{}} accounts={@accounts} classes={@classes} locations={@locations}
            books_closed_through={@actor.tenant.books_closed_through} />
          <div class="mx-6 mb-4">
            <Cards.evidence proposal={@proposal} />
          </div>
        <% else %>
          <Details.details :if={@proposal.kind in [:payment, :invoice_import, :bank_deposit, :bank_category]}
            proposal={@proposal} accounts={Map.new(@accounts, &{&1.id, &1.name})} target={@myself} batch_only={@batch_only}
            payment_blocked={FinancialProposals.payment_approval_required?(@actor.tenant, @proposal)} />
          <div :if={@proposal.kind not in [:payment, :invoice_import, :bank_deposit, :bank_category]} class="px-6 py-4">
            <Cards.card proposal={@proposal} accounts={Map.new(@accounts, &{&1.id, &1.name})} target={@myself} show_links={false} batch_only={@batch_only} />
          </div>
        <% end %>
      <% else %>
        <p :if={!@error} role="status" class="px-6 py-4 text-sm text-base-content/60">Loading proposal…</p>
      <% end %>
    </div>
    """
  end

  @impl true
  def handle_event(_event, _params, %{assigns: %{proposal: proposal}} = socket)
      when is_nil(proposal) or proposal.status != :draft, do: {:noreply, socket}

  def handle_event(event, _params, socket)
      when event in ~w(validate_form add_line remove_line save_entry) and
             not editable_journal?(socket.assigns.proposal, socket.assigns.batch_only),
      do: {:noreply, socket}

  def handle_event("validate_form", params, socket),
    do:
      {:noreply, assign(socket, :form, to_form(journal_form_payload(params, socket), as: :entry))}

  def handle_event("add_line", _, socket) do
    params =
      Map.update!(
        socket.assigns.form.params,
        "lines",
        &(&1 ++
            [%{"line_ref" => Ecto.UUID.generate(), "debit_amount" => "0", "credit_amount" => "0"}])
      )

    {:noreply, assign(socket, :form, to_form(params, as: :entry))}
  end

  def handle_event("remove_line", %{"index" => index}, socket) do
    params = socket.assigns.form.params

    case line_index(index) do
      index when is_integer(index) ->
        lines = params["lines"]

        params =
          if length(lines) > 1,
            do: Map.put(params, "lines", List.delete_at(lines, index)),
            else: params

        {:noreply, assign(socket, :form, to_form(params, as: :entry))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("save_entry", params, socket) do
    proposal = socket.assigns.proposal
    payload = journal_form_payload(params, socket)
    post? = params["save_action"] == "save_and_close" or payload["post_mode"] == "post"

    case FinancialProposals.revise_journal(
           socket.assigns.actor,
           proposal.id,
           proposal.digest,
           Map.delete(payload, "post_mode")
         ) do
      {:ok, saved} ->
        socket =
          socket |> assign(:proposal, saved) |> assign(:form, to_form(saved.payload, as: :entry))

        if post? do
          handle_event("approve_proposal", %{"digest" => saved.digest}, socket)
        else
          send(self(), {:financial_proposal_updated, saved})
          {:noreply, notify_flash(socket, :info, "Proposal updated")}
        end

      {:error, reason} ->
        {:noreply, notify_flash(socket, :error, FinancialProposals.error_message(reason))}
    end
  end

  def handle_event("approve_proposal", %{"digest" => digest}, socket)
      when digest == socket.assigns.proposal.digest do
    case FinancialProposals.approve(socket.assigns.actor, socket.assigns.proposal.id, digest) do
      {:ok, proposal} ->
        send(self(), {:financial_proposal_updated, proposal})
        message = approval_message(proposal.kind)
        {:noreply, socket |> assign(:proposal, proposal) |> notify_flash(:info, message)}

      {:error, :workspace_required} ->
        {:noreply, assign(socket, :batch_only, true)}

      {:error, reason} ->
        {:noreply, notify_flash(socket, :error, FinancialProposals.error_message(reason))}
    end
  end

  def handle_event("approve_proposal", _, socket) do
    {:noreply, notify_flash(socket, :error, FinancialProposals.error_message(:stale_proposal))}
  end

  defp approval_message(:payment), do: "Payment recorded"
  defp approval_message(:invoice_import), do: "Invoice imported"
  defp approval_message(:journal_entry), do: "Entry posted"

  defp notify_flash(socket, kind, message) do
    send(self(), {:put_flash, kind, message})
    socket
  end

  defp update_line_selection(line, "line_account_selected", value),
    do: Map.put(line, "account_id", value)

  defp update_line_selection(line, event, value) do
    key = if event == "line_class_selected", do: "class", else: "location"
    dimensions = line["dimensions"] || %{}

    dimensions =
      if value == "", do: Map.delete(dimensions, key), else: Map.put(dimensions, key, value)

    Map.put(line, "dimensions", dimensions)
  end

  defp merge_line_dimensions(existing, line) do
    Enum.reduce(
      [{"dimension_class", "class"}, {"dimension_location", "location"}],
      existing["dimensions"] || %{},
      fn {field, key}, dimensions ->
        case Map.fetch(line, field) do
          {:ok, ""} -> Map.delete(dimensions, key)
          {:ok, value} -> Map.put(dimensions, key, value)
          :error -> dimensions
        end
      end
    )
  end

  # Row numbers come from the browser, so ignore anything that is not one.
  defp line_index(value) do
    case Integer.parse(to_string(value)) do
      {index, ""} when index >= 0 -> index
      _ -> nil
    end
  end

  defp journal_form_payload(params, socket) do
    lines =
      (params["lines"] || %{})
      |> Enum.map(fn {index, line} -> {line_index(index), line} end)
      |> Enum.reject(fn {index, _} -> is_nil(index) end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {index, line} ->
        existing = Enum.at(socket.assigns.form.params["lines"], index, %{})

        existing
        |> Map.merge(Map.take(line, ["line_ref", "account_id", "debit_amount", "credit_amount"]))
        |> Map.put("description", line["memo"] || "")
        |> Map.put("dimensions", merge_line_dimensions(existing, line))
      end)

    socket.assigns.form.params
    |> Map.merge(params["entry"] || %{})
    |> Map.put("lines", lines)
    |> Map.put("status", "draft")
  end
end
