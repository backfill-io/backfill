# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Audit.ApplicationChanges do
  @moduledoc false

  alias Ash.Query
  alias Backfill.Resources.Finance.{Invoice, VendorBill}
  require Query

  def load(type, mutations, parents, opts) do
    {resource, key} = target(type)

    events =
      for m <- mutations,
          fact = application(type, m, parents, key),
          do: {m.id, fact}

    ids = for {_, event} <- events, change <- event.changes, uniq: true, do: change.id

    query =
      resource
      |> Query.filter(id in ^ids)
      |> Query.select([:document_number, :source_id, :document_date])

    with {:ok, records} <- Ash.read(query, opts) do
      targets = Map.new(records, &{&1.id, &1})
      {:ok, Map.new(events, fn {id, event} -> {id, label(event, targets, resource)} end)}
    end
  end

  defp target(type) when type in ["payment", "credit_memo"], do: {Invoice, "invoice_id"}
  defp target(type) when type in ["bill_payment", "vendor_credit"], do: {VendorBill, "bill_id"}

  defp number(%{document_number: n} = record) when n in [nil, ""], do: record.source_id
  defp number(record), do: record.document_number

  defp label(event, targets, resource) do
    {type, fallback} =
      if resource == Invoice,
        do: {:invoice, "unavailable invoice"},
        else: {:vendor_bill, "unavailable bill"}

    changes =
      event.changes
      |> Enum.map(fn change ->
        target = targets[change.id]

        Map.merge(change, %{
          number: (target && number(target)) || fallback,
          document_date: target && target.document_date,
          target_type: type
        })
      end)
      |> Enum.sort_by(&{&1.number, &1.id})

    %{event | changes: changes}
  end

  # Credit commands retain both sets of allocations even when a reallocation
  # produced no new version. Current edges no longer contain the amounts removed.
  defp application(type, m, _parents, key) when type in ["credit_memo", "vendor_credit"] do
    payload = m.command["payload"] || %{}
    state = get_in(m.command, ["application_evidence", "state"]) || %{}
    issued? = m.operation == :create and payload["approval_status"] == "approved"
    changes = credit_changes(state, key)

    if issued? or changes != [] or m.operation in [:void, :tombstone] do
      %{
        issued?: issued?,
        operation: m.operation,
        currency: payload["currency"],
        remaining: payload["amount_remaining"],
        changes: changes
      }
    end
  end

  defp application(_type, %{result_version_id: nil}, _parents, _key), do: nil

  defp application(_type, m, parents, key) do
    payload = m.command["payload"]
    previous = parents[m.expected_base_version_id]
    state = get_in(m.command, ["application_evidence", "state"])

    with %{"allocations" => allocations} <- state,
         true <- m.operation == :create or is_map(previous),
         {:ok, amount} <- Decimal.cast(payload["amount"]),
         before when is_map(before) <- amounts(active_allocations(previous), key),
         current when is_map(current) <- amounts(allocations, key) do
      payment(m, previous, amount, before, current)
    else
      _missing -> nil
    end
  end

  defp payment(m, previous, amount, before, current) do
    payload = m.command["payload"]
    reversed = m.operation in [:void, :tombstone]
    active = payload["status"] == "completed" and not reversed
    changes = changes(before, if(active, do: current, else: %{}))
    old_amount = changed_amount(previous, amount)

    if reversed or changes != [] or show_amount?(active, previous, old_amount) do
      %{
        operation: m.operation,
        currency: payload["currency"],
        changes: changes,
        amount: amount,
        previous_amount: old_amount,
        remaining: if(active, do: Enum.reduce(Map.values(current), amount, &Decimal.sub(&2, &1)))
      }
    end
  end

  # Cash can change even when every invoice or bill allocation stays the same.
  defp show_amount?(active, previous, old_amount) do
    active and (previous["status"] != "completed" or not is_nil(old_amount))
  end

  defp active_allocations(%{"status" => "completed"} = payload), do: payload["allocations"]
  defp active_allocations(_), do: []

  defp changed_amount(previous, amount) do
    case Decimal.cast(previous["amount"]) do
      {:ok, old} -> unless Decimal.eq?(old, amount), do: old
      :error -> nil
    end
  end

  defp credit_changes(state, key) do
    with previous when is_map(previous) <- amounts(state["base_allocations"], key),
         current when is_map(current) <- amounts(state["allocations"], key) do
      changes(previous, current)
    else
      _missing -> []
    end
  end

  # Never infer a withdrawal from incomplete historical evidence.
  defp amounts(list, key) when is_list(list) do
    Enum.reduce_while(list, %{}, fn item, totals ->
      with %{^key => id, "amount" => value} when is_binary(id) <- item,
           {:ok, amount} <- Decimal.cast(value) do
        {:cont, Map.update(totals, id, amount, &Decimal.add(&1, amount))}
      else
        _invalid -> {:halt, nil}
      end
    end)
  end

  defp amounts(_list, _key), do: nil

  defp changes(previous, current) do
    zero = Decimal.new(0)

    for id <- Enum.uniq(Map.keys(previous) ++ Map.keys(current)),
        from = Map.get(previous, id, zero),
        to = Map.get(current, id, zero),
        not Decimal.eq?(from, to) do
      %{id: id, from: from, to: to, delta: Decimal.sub(to, from)}
    end
  end
end
