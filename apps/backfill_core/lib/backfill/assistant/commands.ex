# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.Commands do
  @moduledoc "Adapts chat turns and tool retries to financial proposals and assistant commands."
  import Ecto.Query
  alias Backfill.{Assistant, FinancialProposals, Repo}
  alias Backfill.Assistant.{BankCategorization, FinanceInbox}
  alias Backfill.Domains.Assistant, as: Store
  alias Backfill.Domains.{Banking, Finance}
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Resources.Finance.Proposal

  import Backfill.FinancialProposals, only: [digest: 1, accounts_valid: 2, workflow_opts: 5]

  def prepare(actor, kind, input, turn, selection) do
    with {:ok, actor} <- Assistant.enabled_actor(actor),
         :ok <- FinancialProposals.can_write(actor, :assistant),
         {:ok, _} <- Store.get_conversation(turn.conversation_id, Assistant.opts(actor)) do
      actor
      |> FinancialProposals.transaction(fn ->
        prepare_once(actor, kind, input, turn, selection)
      end)
      |> tap(&notify_saved(&1, actor))
    end
  end

  # Refresh open reviews and registers only after the receipt and its edits commit.
  defp notify_saved({:ok, %{result: %{"task_id" => id, "fields" => fields}}}, _actor) do
    Phoenix.PubSub.broadcast(
      Backfill.PubSub,
      "inbox_task:#{id}",
      {:inbox_task_updated, id, fields}
    )
  end

  defp notify_saved(
         {:ok,
          %{
            result: %{
              "bank_account_id" => bank_id,
              "categorized_count" => count,
              "transactions" => rows
            }
          }},
         actor
       )
       when count > 0 do
    ids = for %{"status" => "categorized", "transaction_id" => id} <- rows, do: id

    Phoenix.PubSub.broadcast(
      Backfill.PubSub,
      "bank_register:#{actor.tenant.id}",
      {:categories_saved, bank_id, ids}
    )
  end

  defp notify_saved(_result, _actor), do: :ok

  defp prepare_once(actor, kind, input, turn, selection) do
    key = command_key(kind, input, turn)

    with {:ok, existing} <- recover_command(actor, kind, input, turn, key) do
      if existing do
        {:ok, %{proposal_id: existing.id, status: existing.status, result: existing.result}}
      else
        save_proposal(actor, kind, input, turn, key, selection)
      end
    end
  end

  # An interrupted register pass may resume with different tool ordering or batch boundaries.
  # Keep its completed batches addressable independently of the model's tool index.
  defp command_key(:bank_categorization, input, turn),
    do: "#{turn.id}:bank:#{digest(input)}"

  defp command_key(_kind, _input, turn), do: "#{turn.id}:#{turn.tool_index}"

  defp recover_command(actor, kind, input, turn, key) do
    prior =
      Repo.all(
        from(p in Proposal, where: p.tenant_id == ^actor.tenant.id and p.message_id == ^turn.id)
      )

    retry? = turn.data["retrying"] == true
    identity = {kind, digest(input)}
    matching = Enum.find(prior, &({&1.kind, &1.evidence["input_digest"]} == identity))
    existing = if retry?, do: matching, else: Enum.find(prior, &(&1.command_key == key))

    case {existing, retry?, prior} do
      {nil, false, _} ->
        {:ok, nil}

      {nil, true, []} ->
        {:ok, nil}

      {nil, true, prior} when kind == :bank_categorization ->
        resume_bank_account(prior, input["bank_account_id"])

      {^matching, _, _} when not is_nil(matching) ->
        {:ok, matching}

      _ ->
        {:error,
         "This turn already saved a draft. Review it or send a new request for additional work."}
    end
  end

  defp resume_bank_account(prior, bank_account_id) do
    if Enum.all?(
         prior,
         &(&1.kind == :bank_categorization and &1.payload["bank_account_id"] == bank_account_id)
       ),
       do: {:ok, nil},
       else: {:error, "Send a new request to categorize another account."}
  end

  defp save_proposal(actor, kind, input, turn, key, selection) do
    source = %{
      origin: :assistant,
      conversation_id: turn.conversation_id,
      message_id: turn.id,
      command_key: key,
      evidence:
        Map.take(turn.data || %{}, ["attachments", "context"])
        |> Map.put("input_digest", digest(input))
    }

    with {:ok, proposal} <- prepare_command(actor, kind, input, source, selection) do
      {:ok, %{proposal_id: proposal.id, status: proposal.status, result: proposal.result}}
    end
  end

  defp prepare_command(actor, kind, input, source, _selection)
       when kind in [:payment, :journal_entry] do
    FinancialProposals.stage_review(actor, kind, input, source)
  end

  # These tools return a receipt or an editor link and retain their own workflow.
  defp prepare_command(actor, kind, input, source, selection) do
    with {:ok, payload, result} <- build(kind, input, actor, source.command_key, selection) do
      Finance.create_proposal(
        Map.merge(source, %{
          tenant_id: actor.tenant.id,
          proposed_by_id: actor.user.id,
          kind: kind,
          status: if(kind == :bank_categorization, do: :complete, else: :draft),
          payload: payload,
          digest: digest(payload),
          result: result
        }),
        Assistant.opts(actor)
      )
    end
  end

  defp build(:invoice, input, actor, key, _selection) do
    with {:ok, customer} <-
           Finance.get_canonical_customer(input["customer_id"], Assistant.opts(actor)),
         :ok <- accounts_valid(actor, input["lines"]) do
      lines =
        Enum.with_index(input["lines"], 1)
        |> Enum.map(fn {line, index} ->
          amount = Decimal.mult(Decimal.new(line["quantity"]), Decimal.new(line["unit_price"]))

          line
          |> Map.put("line_type", "line_item")
          |> Map.put("amount", Decimal.to_string(amount))
          |> Map.put("line_key", "#{key}:#{index}")
        end)

      total =
        Enum.reduce(lines, Decimal.new(0), fn line, total ->
          Decimal.add(
            total,
            Decimal.add(Decimal.new(line["amount"]), Decimal.new(line["tax_amount"]))
          )
        end)

      tax = Enum.reduce(lines, Decimal.new(0), &Decimal.add(&2, Decimal.new(&1["tax_amount"])))

      lines =
        if Decimal.positive?(tax) do
          lines ++
            [
              %{
                "line_key" => "#{key}:tax",
                "line_type" => "tax",
                "description" => "Sales tax",
                "amount" => Decimal.to_string(tax)
              }
            ]
        else
          lines
        end

      payload =
        input
        |> Map.drop(["due_date"])
        |> Map.merge(%{
          "invoice_id" => key,
          "status" => "draft",
          "source_system" => "manual_ui",
          "customer_name" => customer.name,
          "issued_at" => input["document_date"] <> "T00:00:00Z",
          "due_at" => input["due_date"] <> "T00:00:00Z",
          "lines" => lines,
          "total_amount" => Decimal.to_string(total)
        })

      with {:ok, %{document_id: id}} <-
             InvoiceWorkflow.process(
               actor.tenant,
               payload,
               workflow_opts(actor, :create, key, nil, __MODULE__)
             ) do
        {:ok, payload, %{"document_id" => id, "state" => "draft"}}
      end
    end
  rescue
    _ -> {:error, "Check the invoice quantities, prices, tax amounts, and dates."}
  end

  defp build(:category, input, actor, _key, selection) do
    with %{"type" => "bank_transaction", "id" => id} <- selection,
         true <- id == input["transaction_id"],
         {:ok, %{status: :pending} = record} <-
           Banking.get_bank_transaction(id, Assistant.opts(actor)),
         {:ok, _field} <- Assistant.category_account_field(actor, input) do
      {:ok, input,
       %{"transaction_digest" => digest(Map.take(record, [:id, :updated_at, :status]))}}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _ -> {:error, "Select a pending transaction and a valid active account."}
    end
  end

  defp build(:invoice_extraction, input, actor, _key, _selection),
    do: FinanceInbox.revise_invoice(actor, input)

  defp build(:bank_categorization, input, actor, _key, _selection),
    do: BankCategorization.apply(actor, input)
end
