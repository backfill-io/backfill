# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Batch do
  @moduledoc """
  Human review of selected API invoice imports and payments. A batch ID helps
  find related work. Only explicitly selected revisions can change the books.
  """

  alias Backfill.Domains.{Finance, Inbox}
  alias Backfill.FinancialProposals

  @limit 100
  @invalid {:error, :invalid_selection}

  @doc "Return a complete preview or reject the selection without dropping any tasks."
  def preview_selected(actor, task_ids) do
    with :ok <- validate_ids(task_ids),
         {:ok, actor} <- reviewer(actor),
         {:ok, tasks} <- open_tasks(actor, task_ids),
         true <- length(tasks) == length(task_ids),
         ids = Enum.map(tasks, & &1.source_id),
         :ok <- validate_ids(ids),
         {:ok, proposals} <- external_proposals(actor, ids),
         true <- length(proposals) == length(tasks),
         by_id = Map.new(tasks, &{&1.id, &1}),
         true <- Enum.all?(proposals, &reviewable?(&1, by_id)),
         false <- FinancialProposals.batch_review_required?(actor, proposals),
         :ok <- check_payments(actor, proposals) do
      {:ok, proposals}
    else
      true -> {:error, :workspace_required}
      false -> @invalid
      error -> error
    end
  end

  @doc """
  Approve each reviewed revision in its own transaction. The single approval
  path rechecks membership, digest, task pairing and status under lock. A failed
  invoice does not block independent work or add its payments to the selection.
  """
  def approve_selected(actor, pairs) when is_list(pairs) and length(pairs) in 1..@limit do
    ids = for {id, digest} <- pairs, is_binary(digest) and digest != "", do: id

    with true <- length(ids) == length(pairs),
         :ok <- validate_ids(ids),
         {:ok, actor} <- reviewer(actor),
         {:ok, proposals} <- external_proposals(actor, ids),
         :ok <- check_payments(actor, proposals) do
      reviewed = Map.new(pairs)

      results =
        for proposal <- proposals do
          {proposal.id, FinancialProposals.approve(actor, proposal.id, reviewed[proposal.id])}
        end

      missing = ids -- Enum.map(proposals, & &1.id)
      results ++ Enum.map(missing, &{&1, {:error, :invalid_proposal}})
    else
      false -> @invalid
      error -> error
    end
  end

  def approve_selected(_, _), do: @invalid

  # Catch settings changes before the first invoice in a mixed selection.
  # Each payment is checked again in its own transaction.
  defp check_payments(actor, proposals) do
    if Enum.any?(proposals, &FinancialProposals.payment_approval_required?(actor.tenant, &1)),
      do: {:error, :payment_approval_required},
      else: :ok
  end

  defp reviewer(actor) do
    with {:ok, current} <- FinancialProposals.refresh_actor(actor),
         :ok <- FinancialProposals.can_write(current, :api) do
      {:ok, current}
    end
  end

  defp open_tasks(actor, ids) do
    Inbox.list_tasks(
      tenant: actor.tenant.id,
      actor: actor,
      authorize?: true,
      query: [
        filter: [
          id: [in: ids],
          source_type: "financial_proposal",
          task_type: [in: [:invoice_import_review, :payment_review]],
          status: [in: [:open, :in_progress]]
        ]
      ]
    )
  end

  defp external_proposals(actor, ids) do
    query = [
      filter: [id: [in: ids], origin: :api, kind: [in: [:invoice_import, :payment]]],
      sort: [inserted_at: :asc, id: :asc]
    ]

    with {:ok, proposals} <-
           Finance.list_proposals(
             tenant: actor.tenant.id,
             actor: actor,
             authorize?: true,
             query: query
           ) do
      # Payments may name a selected invoice. Preserve submission order within each kind.
      {:ok, Enum.sort_by(proposals, &(&1.kind == :payment))}
    end
  end

  defp reviewable?(%{status: :draft} = proposal, tasks) do
    case tasks[proposal.result["task_id"]] do
      nil ->
        false

      task ->
        FinancialProposals.paired?(proposal, task) and
          FinancialProposals.digest(proposal.payload) == proposal.digest
    end
  end

  defp reviewable?(_, _), do: false

  defp validate_ids(ids) when is_list(ids) and length(ids) in 1..@limit do
    if Enum.all?(ids, &valid_id?/1) and Enum.uniq(ids) == ids, do: :ok, else: @invalid
  end

  defp validate_ids(_), do: @invalid

  defp valid_id?(<<_::binary-size(36)>> = id), do: Ecto.UUID.cast(id) == {:ok, id}
  defp valid_id?(_), do: false
end
