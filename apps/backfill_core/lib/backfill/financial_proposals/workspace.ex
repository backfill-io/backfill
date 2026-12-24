# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Workspace do
  @moduledoc """
  Named operator reviews. One frozen human decision authorizes only the selected
  revisions. Ledger writes and their individual receipts commit together, so
  replaying a request after a disconnect only attempts unfinished items.
  """

  alias Backfill.{FinancialProposals, Repo}
  alias Backfill.FinancialProposals.{Evidence, Posting, Preview, ReviewAccess}
  alias Backfill.FinancialProposals.Workspace.{Change, Store}

  @invalid {:error, :invalid_selection}
  @stale {:error, :stale_proposal}
  @preview_ttl 600

  def list(actor), do: run(actor, &list_owned/1)

  defp list_owned(actor) do
    batches = Store.list(actor)
    ids = Enum.flat_map(batches, & &1.item_ids) |> Enum.uniq()

    with {:ok, items} <- Store.items(actor, ids) do
      by_id = Map.new(items, &{&1.id, &1})

      {:ok,
       batches
       |> Enum.filter(fn b ->
         Enum.all?(b.item_ids, &ReviewAccess.allowed?(actor, by_id[&1].kind))
       end)
       |> Enum.map(fn batch ->
         view(actor, batch, Enum.map(batch.item_ids, &Map.fetch!(by_id, &1)))
       end)}
    end
  end

  def inbox(actor) do
    run(actor, fn actor -> {:ok, Enum.map(Store.inbox(actor), &Change.view(&1, %{}))} end)
  end

  def show(actor, id) do
    run(actor, fn actor ->
      with {:ok, batch} <- Store.batch(actor, id), do: render(actor, batch)
    end)
  end

  def evidence(actor, id, item_id) do
    run(actor, fn actor ->
      with {:ok, batch} <- Store.batch(actor, id),
           true <- item_id in batch.item_ids,
           {:ok, [item]} <- Store.items(actor, [item_id]),
           true <- ReviewAccess.allowed?(actor, item.kind) do
        Change.evidence(actor, item)
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp render(actor, batch) do
    with {:ok, items} <- Store.items(actor, batch.item_ids),
         true <- Enum.all?(items, &ReviewAccess.allowed?(actor, &1.kind)) do
      {:ok, view(actor, batch, items)}
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  defp view(actor, batch, items) do
    view = %{
      id: batch.id,
      title: batch.title,
      revision: batch.revision,
      items:
        Posting.annotate(
          actor.tenant.id,
          Enum.map(items, &Change.view(&1, batch.outcomes)),
          batch.outcomes
        )
    }

    if batch.execution_id do
      request = Store.request(actor, batch.execution_id)
      Map.put(view, :resume, request.approval["selection"])
    else
      view
    end
  end

  def create(actor, %{"title" => title} = params, key)
      when is_binary(title) and map_size(params) == 1 and byte_size(title) in 1..240 do
    if valid_title?(title) do
      write(actor, "create", nil, params, key, fn actor ->
        {:ok, Store.new(actor, String.trim(title)), nil}
      end)
    else
      @invalid
    end
  end

  def create(_, _, _), do: @invalid

  defp valid_title?(s) when is_binary(s) and byte_size(s) in 1..240,
    do: String.trim(s) != "" and not Regex.match?(~r/[[:cntrl:]]/, s)

  defp valid_title?(_), do: false

  def changes(actor, id, %{"revision" => revision, "changes" => changes} = params, key)
      when map_size(params) == 2 and is_list(changes) and length(changes) in 1..100 do
    result =
      Evidence.with_rollback_cleanup(fn ->
        write(actor, "changes", id, params, key, &edit(&1, id, revision, changes))
      end)

    if match?({:ok, _}, result) and Enum.any?(changes, &(&1["action"] == "dismiss")),
      do: FinancialProposals.notify_inbox(actor)

    result
  end

  def changes(_, _, _, _), do: @invalid

  defp edit(actor, id, revision, changes) do
    with {:ok, batch} <- editable(actor, id, revision),
         {:ok, title, changes} <- title(batch, changes),
         {:ok, ids} <- stage(actor, batch.item_ids, changes) do
      updated =
        Store.save(batch, title: title, item_ids: ids, revision: revision + 1, preview: nil)

      {:ok, updated, nil}
    end
  end

  defp title(_, [%{"action" => "rename", "title" => title} = change | rest])
       when map_size(change) == 2 do
    if valid_title?(title), do: {:ok, String.trim(title), rest}, else: @invalid
  end

  defp title(batch, changes), do: {:ok, batch.title, changes}

  defp stage(actor, ids, changes) do
    Enum.reduce_while(changes, {:ok, ids}, fn change, {:ok, acc} ->
      case Change.stage(actor, acc, change) do
        {:ok, new_ids} -> {:cont, {:ok, new_ids}}
        error -> {:halt, error}
      end
    end)
  end

  defp write(actor, op, id, params, key, action) do
    run(actor, fn actor ->
      persist = fn _ -> action.(actor) end

      with {:ok, request} <- Store.once(actor, op, id, params, key, persist),
           {:ok, batch} <- Store.batch(actor, request.batch_id) do
        render(actor, batch)
      end
    end)
  end

  defp editable(actor, id, revision) do
    case Store.batch(actor, id, true) do
      {:ok, %{revision: ^revision, execution_id: nil}} = result -> result
      {:ok, _} -> @stale
      error -> error
    end
  end

  def preview(actor, id, %{"revision" => rev, "ids" => ids} = params)
      when map_size(params) == 2 do
    run(actor, fn actor ->
      with {:ok, batch} <- editable(actor, id, rev),
           {:ok, items} <- selected(actor, batch, ids),
           {:ok, forecast} <- Preview.build(actor, items) do
        ref =
          FinancialProposals.digest(
            {actor.tenant.id, actor.user.id, id, params, forecast.fingerprint,
             :crypto.strong_rand_bytes(32)}
          )

        approval = review_context(forecast, params, ref, items)
        Store.save(batch, preview: approval)

        {:ok,
         %{
           ready: forecast.ready?,
           fingerprint: ref,
           items: forecast.items,
           totals: forecast.totals
         }}
      end
    end)
  end

  def preview(_, _, _), do: @invalid

  defp review_context(%{ready?: false}, _, _, _), do: nil

  defp review_context(forecast, params, ref, items) do
    %{
      "selection" => Map.put(params, "fingerprint", ref),
      "forecast" => forecast.fingerprint,
      "expires" => System.system_time(:second) + @preview_ttl,
      "expected" => Map.new(forecast.items, &{&1.id, &1.fingerprint}),
      "line_signatures" => Map.new(forecast.items, &{&1.id, Posting.expected(&1)}),
      "order" => ordered_ids(items)
    }
  end

  defp ordered_ids(items) do
    items |> Enum.sort_by(&(&1.kind in [:payment, :bank_deposit])) |> Enum.map(& &1.id)
  end

  defp selected(actor, batch, ids) when is_list(ids) and length(ids) in 1..100 do
    with true <- Enum.uniq(ids) == ids and ids -- batch.item_ids == [],
         {:ok, items} <- Store.items(actor, ids, true),
         true <- Enum.all?(items, &(&1.status == :draft and Change.allowed?(actor, &1.kind))),
         :ok <- Change.lock_inputs(actor, items),
         true <- Enum.all?(items, &match?({:ok, _}, Evidence.verify(&1, actor))) do
      {:ok, items}
    else
      _ -> @invalid
    end
  end

  defp selected(_, _, _), do: @invalid

  def execute(actor, id, params, key, authorize \\ fn -> :ok end)

  def execute(
        actor,
        id,
        %{"revision" => _, "ids" => _, "fingerprint" => _} = params,
        key,
        authorize
      )
      when map_size(params) == 3 do
    with {:ok, request} <- run(actor, &decide(&1, id, params, key)),
         :ok <- resume(actor, request, authorize) do
      show(actor, id)
    end
  end

  def execute(_, _, _, _, _), do: @invalid

  defp decide(actor, id, params, key) do
    reserve = &reserve(actor, id, params, &1)

    with {:ok, request} <- Store.once(actor, "execute", id, params, key, reserve),
         do: {:ok, Store.original(actor, request)}
  end

  # A client can lose its key while an execution is unfinished. The owner may
  # continue that exact decision under a new key, never approve a different one.
  defp reserve(actor, id, params, request_id) do
    case Store.batch(actor, id, true) do
      {:ok, %{execution_id: open} = batch} when is_binary(open) ->
        if Store.request(actor, open).approval["selection"] == params,
          do: {:ok, batch, %{"resumes" => open}},
          else: @stale

      _ ->
        approve(actor, id, params, request_id)
    end
  end

  defp approve(actor, id, params, request_id) do
    with {:ok, batch} <- editable(actor, id, params["revision"]),
         %{"selection" => ^params} = approval <- batch.preview,
         true <- approval["expires"] > System.system_time(:second),
         {:ok, items} <- selected(actor, batch, params["ids"]),
         {:ok, %{ready?: true} = fresh} <- Preview.build(actor, items),
         true <- fresh.fingerprint == approval["forecast"] do
      batch =
        Store.save(batch, execution_id: request_id, preview: nil, revision: batch.revision + 1)

      {:ok, batch, approval}
    else
      _ -> @stale
    end
  end

  defp resume(actor, request, authorize) do
    Enum.reduce_while(request.approval["order"], :ok, fn id, _ ->
      case step(actor, request, id, authorize) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp step(actor, request, id, authorize) do
    result =
      locked_step(actor, request, id, fn actor, batch, req ->
        with :ok <- authorize.(),
             {:ok, item} <- recheck(actor, req, id),
             {:ok, saved} <- Change.apply_item(actor, item) do
          receipt(batch, req, id, "applied", saved.result["document_id"])
        else
          {:error, reason} when reason in [:forbidden, :unauthorized] ->
            {:error, reason}

          {:error, reason}
          when reason in [:stale_proposal, :duplicate_invoice, :duplicate_payment] ->
            {:error, :held}

          _ ->
            {:error, :failed}
        end
      end)

    # If the accounting workflow failed its whole transaction was rolled back.
    # Record the failure under a fresh lock, never overwriting a racing success.
    case result do
      {:ok, "applied"} ->
        FinancialProposals.notify_inbox(actor)
        result

      {:ok, _} ->
        result

      {:error, reason} when reason in [:forbidden, :unauthorized] ->
        result

      {:error, reason} ->
        status = if reason == :held, do: "held", else: "failed"

        locked_step(actor, request, id, fn _, batch, req ->
          receipt(batch, req, id, status, nil)
        end)
    end
  end

  defp locked_step(actor, request, id, action) do
    run(actor, fn actor ->
      with {:ok, batch} <- Store.batch(actor, request.batch_id, true) do
        apply_once(actor, batch, Store.request(actor, request.id), id, action)
      end
    end)
  end

  defp apply_once(actor, batch, req, id, action) do
    cond do
      Map.has_key?(req.receipts, id) -> {:ok, :done}
      batch.execution_id != req.id or id not in batch.item_ids -> @stale
      true -> action.(actor, batch, req)
    end
  end

  defp recheck(actor, req, id) do
    with {:ok, [item]} <- Store.items(actor, [id], true),
         true <- item.status == :draft and Change.allowed?(actor, item.kind),
         :ok <- Change.lock_inputs(actor, [item]),
         {:ok, %{ready?: true, items: [impact]}} <- Preview.build(actor, [item]),
         true <- impact.fingerprint == req.approval["expected"][id] do
      {:ok, item}
    else
      _ -> @stale
    end
  end

  defp receipt(batch, req, id, status, document) do
    entry = %{
      "status" => status,
      "document_id" => document,
      "line_signature" => get_in(req.approval, ["line_signatures", id]),
      "at" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    receipts = Map.put(req.receipts, id, entry)
    Store.save(req, receipts: receipts)
    done = map_size(receipts) == length(req.approval["order"])

    Store.save(batch,
      outcomes: Map.put(batch.outcomes, id, entry),
      execution_id: if(done, do: nil, else: req.id)
    )

    {:ok, status}
  end

  defp run(actor, action) do
    with {:ok, current} <- FinancialProposals.refresh_actor(actor),
         :ok <- ReviewAccess.session(current) do
      Repo.transact(fn -> scoped(current, action) end)
    end
  end

  defp scoped(current, action) do
    Repo.put_tenant(current.tenant.id)

    with :ok <- Store.lock_owner(current) do
      Repo.with_tenant(current.tenant.id, fn -> action.(current) end)
    end
  end
end
