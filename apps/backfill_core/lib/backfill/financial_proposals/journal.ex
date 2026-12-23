# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Journal do
  @moduledoc "Prepares, revises and posts a reviewed journal draft against its saved revision."

  import Backfill.FinancialProposals,
    only: [opts: 1, digest: 1, workflow_opts: 3, workflow_opts: 4, accounts_valid: 2]

  alias Ash.Resource.Info, as: ResourceInfo
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Inbound.Finance.JournalEntryWorkflow
  alias Backfill.Provenance.ManualJournalCommandIdentity
  alias Backfill.Resources.Finance.JournalEntry

  def prepare(actor, input, key) do
    payload = input |> Map.put("status", "draft") |> journal_line_refs(actor, key)

    with :ok <- accounts_valid(actor, payload["lines"]),
         {:ok, entry} <-
           JournalEntryWorkflow.create(
             actor.tenant,
             journal_payload(payload),
             workflow_opts(actor, :create, key)
           ),
         {:ok, entry} <-
           Ledger.read_one_journal_entry(
             entry.id,
             Keyword.put(opts(actor), :load, [:lines])
           ) do
      {:ok, payload,
       %{
         "document_id" => entry.id,
         "entry_digest" => digest(journal_snapshot(entry)),
         "state" => "draft"
       }}
    end
  end

  def revise(actor, proposal, payload) do
    # Include the saved revision, so returning to an earlier edit is a new command.
    edit = ":edit:" <> digest({payload, proposal.result["entry_digest"]})
    payload = journal_line_refs(payload, actor, proposal.id <> edit)

    with {:ok, entry} <- locked_journal(actor, proposal),
         true <- digest(journal_snapshot(entry)) == proposal.result["entry_digest"],
         :ok <- accounts_valid(actor, payload["lines"]),
         {:ok, updated} <-
           JournalEntryWorkflow.update_draft(
             entry,
             journal_payload(payload),
             workflow_opts(
               actor,
               :update_draft,
               proposal.command_key <> edit,
               entry.id
             )
           ),
         {:ok, loaded} <-
           Ledger.read_one_journal_entry(
             updated.id,
             Keyword.put(opts(actor), :load, [:lines])
           ),
         {:ok, saved} <-
           Finance.update_proposal(
             proposal,
             %{
               payload: payload,
               digest: digest(payload),
               result: Map.put(proposal.result, "entry_digest", digest(journal_snapshot(loaded)))
             },
             opts(actor)
           ) do
      {:ok, saved}
    else
      false -> {:error, :stale_proposal}
      {:error, _} = error -> error
      _ -> {:error, :stale_proposal}
    end
  end

  def commit(proposal, actor) do
    with {:ok, entry} <- locked_journal(actor, proposal),
         true <- proposal.result["entry_digest"] == digest(journal_snapshot(entry)),
         {:ok, posted} <-
           JournalEntryWorkflow.post(
             entry,
             workflow_opts(actor, :post, proposal.command_key <> ":post", entry.id)
           ) do
      {:ok, %{"document_id" => posted.id, "state" => "posted"}}
    else
      false -> {:error, :stale_proposal}
      error -> error
    end
  end

  defp journal_line_refs(payload, actor, key) do
    Map.update!(payload, "lines", fn lines ->
      lines
      |> Enum.with_index(1)
      |> Enum.map(fn {line, ordinal} ->
        Map.put_new(
          line,
          "line_ref",
          ManualJournalCommandIdentity.line_ref(actor.tenant.id, key, ordinal)
        )
      end)
    end)
  end

  defp journal_payload(payload) do
    lines = Enum.map(payload["lines"], fn line -> Map.reject(line, &zero_amount?/1) end)
    Map.put(payload, "lines", lines)
  end

  defp zero_amount?({key, value}) when key in ["debit_amount", "credit_amount"] do
    case Decimal.parse(to_string(value)) do
      {amount, ""} -> Decimal.equal?(amount, 0)
      _ -> false
    end
  end

  defp zero_amount?(_), do: false

  defp locked_journal(actor, proposal) do
    Ledger.read_one_journal_entry(
      proposal.result["document_id"],
      opts(actor) ++ [load: [:lines], query: [lock: :for_update]]
    )
  end

  defp journal_snapshot(entry) do
    fields = ResourceInfo.attributes(JournalEntry) |> Enum.map(& &1.name)

    lines =
      Enum.map(entry.lines, fn line ->
        fields = ResourceInfo.attributes(line.__struct__) |> Enum.map(& &1.name)
        Map.take(line, fields)
      end)
      |> Enum.sort_by(& &1.id)

    Map.take(entry, fields) |> Map.put(:lines, lines)
  end
end
