# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.Commands do
  @moduledoc "Transactional assistant draft and approval boundary. The model cannot invoke approval."
  import Ecto.Query
  alias Ash.Resource.Info, as: ResourceInfo
  alias Backfill.{Assistant, Permissions, Repo}
  alias Backfill.Assistant.{BankCategorization, FinanceInbox, Runtime}
  alias Backfill.Domains.Assistant, as: Store
  alias Backfill.Domains.{Banking, Finance, Inbox, Ledger}
  alias Backfill.Inbound.Finance.{InvoiceWorkflow, JournalEntryWorkflow, PaymentWorkflow}
  alias Backfill.Provenance.ManualJournalCommandIdentity
  alias Backfill.Resources.Assistant.Proposal
  alias Backfill.Resources.Finance.{Invoice, JournalEntry}

  def digest(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode16(case: :lower)

  def prepare(actor, kind, input, turn, selection) do
    with {:ok, actor} <- Assistant.enabled_actor(actor),
         :ok <- can_write(actor),
         {:ok, _} <- Store.get_conversation(turn.conversation_id, Assistant.opts(actor)) do
      actor
      |> transaction(fn -> prepare_once(actor, kind, input, turn, selection) end)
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

  def approve(actor, id, expected_digest) do
    with {:ok, actor} <- Assistant.refresh_actor(actor), :ok <- can_write(actor) do
      transaction(actor, fn -> approve_locked(actor, id, expected_digest) end)
    end
  end

  defp approve_locked(actor, id, expected_digest) do
    with {:ok, _} <- Store.get_proposal(id, Assistant.opts(actor)),
         %Proposal{} = proposal <-
           Repo.one(
             from(p in Proposal,
               where: p.id == ^id and p.tenant_id == ^actor.tenant.id,
               lock: "FOR UPDATE"
             )
           ),
         true <- proposal.digest == expected_digest do
      finish_approval(proposal, actor)
    else
      false -> {:error, :stale_proposal}
      nil -> {:error, :not_found}
      error -> error
    end
  end

  defp finish_approval(%{status: :complete} = proposal, _actor), do: {:ok, proposal}

  defp finish_approval(proposal, actor) do
    with {:ok, result} <- commit(proposal, actor),
         {:ok, saved} <-
           Store.update_proposal(
             proposal,
             %{status: :complete, result: Map.merge(proposal.result, result)},
             Assistant.opts(actor)
           ),
         :ok <- resolve_task(actor, saved) do
      {:ok, saved}
    end
  end

  def revise_journal(actor, id, expected_digest, payload) do
    with {:ok, actor} <- Assistant.refresh_actor(actor), :ok <- can_write(actor) do
      transaction(actor, fn -> revise_locked(actor, id, expected_digest, payload) end)
    end
  end

  defp revise_locked(actor, id, expected_digest, payload) do
    with {:ok, _} <- Store.get_proposal(id, Assistant.opts(actor)),
         %Proposal{kind: :journal_entry, status: :draft} = proposal <-
           Repo.one(
             from(p in Proposal,
               where: p.id == ^id and p.tenant_id == ^actor.tenant.id,
               lock: "FOR UPDATE"
             )
           ),
         true <- proposal.digest == expected_digest,
         {:ok, entry} <- locked_journal(actor, proposal),
         true <- digest(journal_snapshot(entry)) == proposal.result["entry_digest"],
         # Include the saved revision, so returning to an earlier edit is a new command.
         edit = ":edit:" <> digest({payload, proposal.result["entry_digest"]}),
         payload = journal_line_refs(payload, actor, id <> edit),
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
             Keyword.put(Assistant.opts(actor), :load, [:lines])
           ),
         {:ok, saved} <-
           Store.update_proposal(
             proposal,
             %{
               payload: payload,
               digest: digest(payload),
               result: Map.put(proposal.result, "entry_digest", digest(journal_snapshot(loaded)))
             },
             Assistant.opts(actor)
           ) do
      {:ok, saved}
    else
      false -> {:error, :stale_proposal}
      {:error, _} = error -> error
      _ -> {:error, :stale_proposal}
    end
  end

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
    with {:ok, payload, result} <- build(kind, input, actor, key, selection),
         {:ok, proposal} <-
           Store.create_proposal(
             %{
               tenant_id: actor.tenant.id,
               conversation_id: turn.conversation_id,
               message_id: turn.id,
               command_key: key,
               kind: kind,
               status: if(kind == :bank_categorization, do: :complete, else: :draft),
               payload: payload,
               digest: digest(payload),
               result: result,
               evidence:
                 Map.take(turn.data || %{}, ["attachments", "context"])
                 |> Map.put("input_digest", digest(input))
             },
             Assistant.opts(actor)
           ),
         {:ok, proposal} <- ensure_task(actor, proposal) do
      {:ok, %{proposal_id: proposal.id, status: proposal.status, result: proposal.result}}
    end
  end

  defp build(:journal_entry, input, actor, key, _selection) do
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
             Keyword.put(Assistant.opts(actor), :load, [:lines])
           ) do
      {:ok, payload,
       %{
         "document_id" => entry.id,
         "entry_digest" => digest(journal_snapshot(entry)),
         "state" => "draft"
       }}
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
             InvoiceWorkflow.process(actor.tenant, payload, workflow_opts(actor, :create, key)) do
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

  defp build(:payment, input, actor, _key, _selection) do
    with {:ok, invoice} <- valid_payment(actor, input) do
      {:ok, input,
       %{
         "invoice_digest" => digest(Assistant.invoice_summary(invoice)),
         "balance_due" => to_string(Assistant.invoice_balance(invoice)),
         "invoice_number" => invoice.document_number,
         "customer_name" => Assistant.invoice_summary(invoice).customer_name
       }}
    end
  end

  defp commit(%{kind: :journal_entry} = proposal, actor) do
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

  defp commit(%{kind: :payment} = proposal, actor) do
    input = proposal.payload
    invoice_id = input["invoice_id"]

    Repo.one(
      from(i in Invoice,
        where: i.id == ^invoice_id and i.tenant_id == ^actor.tenant.id,
        lock: "FOR UPDATE"
      )
    )

    with {:ok, invoice} <- valid_payment(actor, input),
         true <- digest(Assistant.invoice_summary(invoice)) == proposal.result["invoice_digest"] do
      occurred_at = input["payment_date"] <> "T00:00:00Z"

      payload = %{
        "amount" => input["amount"],
        "currency" => input["currency"],
        "status" => "completed",
        "occurred_at" => occurred_at,
        "customer_id" => invoice.customer_id,
        "deposit_to_account_id" => input["deposit_account_id"],
        "reference_number" => input["reference"],
        "invoice_id" => invoice.id,
        "allocations" => [
          %{
            "invoice_id" => invoice.id,
            "amount" => input["amount"],
            "allocated_at" => occurred_at
          }
        ],
        "metadata" => %{"allocations" => %{invoice.id => input["amount"]}}
      }

      opts =
        workflow_opts(actor, :apply, proposal.command_key <> ":record")
        |> Keyword.put(:atomic_payment_application?, true)

      with {:ok, %{document_id: id}} <- PaymentWorkflow.process(actor.tenant, payload, opts) do
        {:ok, %{"document_id" => id, "state" => "recorded", "posting" => "processing"}}
      end
    else
      false -> {:error, :stale_proposal}
      error -> error
    end
  end

  defp commit(_proposal, _actor),
    do: {:error, "Use the linked document or transaction editor to finish this action."}

  defp valid_payment(actor, input) do
    with {:ok, invoice} <-
           Finance.get_canonical_invoice(
             input["invoice_id"],
             Keyword.put(Assistant.opts(actor), :load, [:customer])
           ),
         # Settling into receivables would debit and credit the same account.
         {:ok, %{active: true, type: "asset", slot: slot}} when slot != "ar" <-
           Ledger.get_canonical_account(input["deposit_account_id"], Assistant.opts(actor)),
         {:ok, _} <- Date.from_iso8601(input["payment_date"]),
         {amount, ""} <- Decimal.parse(input["amount"]),
         true <- Decimal.positive?(amount),
         true <- input["currency"] == invoice.currency,
         %Decimal{} = balance <- Assistant.invoice_balance(invoice),
         true <- Decimal.compare(amount, balance) in [:lt, :eq],
         true <- invoice.approval_status == :approved,
         {:ok, payments} <-
           Finance.list_canonical_payments(
             Keyword.put(Assistant.opts(actor), :query,
               filter: [customer_id: invoice.customer_id]
             )
           ) do
      duplicate? =
        Enum.any?(payments, fn payment ->
          (payment.status not in [:void, :voided, "void", "voided"] and
             payment.currency == invoice.currency and
             Decimal.equal?(payment.amount, amount) and payment.occurred_at) &&
            Date.to_iso8601(DateTime.to_date(payment.occurred_at)) == input["payment_date"]
        end)

      if duplicate?, do: {:error, :duplicate_payment}, else: {:ok, invoice}
    else
      _ -> {:error, :invalid_payment}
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

  defp accounts_valid(actor, lines) when is_list(lines) do
    Enum.reduce_while(lines, :ok, fn line, :ok ->
      case Ledger.get_canonical_account(line["account_id"], Assistant.opts(actor)) do
        {:ok, %{active: true}} -> {:cont, :ok}
        _ -> {:halt, {:error, "Choose active accounts from this company's chart of accounts."}}
      end
    end)
  end

  defp accounts_valid(_, _), do: {:error, "Journal lines are required."}

  defp locked_journal(actor, proposal) do
    id = proposal.result["document_id"]

    Repo.one(
      from(e in JournalEntry,
        where: e.id == ^id and e.tenant_id == ^actor.tenant.id,
        lock: "FOR UPDATE"
      )
    )

    Ledger.read_one_journal_entry(id, Keyword.put(Assistant.opts(actor), :load, [:lines]))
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

  defp ensure_task(actor, %{kind: :journal_entry} = proposal) do
    with {:ok, task} <-
           Inbox.create_task(
             %{
               tenant_id: actor.tenant.id,
               task_type: :journal_entry_review,
               source_type: "journal_entry",
               source_id: proposal.result["document_id"],
               title: proposal.payload["memo"] || "Review journal entry",
               metadata: %{"proposal_id" => proposal.id}
             },
             Assistant.opts(actor)
           ) do
      Store.update_proposal(
        proposal,
        %{result: Map.put(proposal.result, "task_id", task.id)},
        Assistant.opts(actor)
      )
    end
  end

  defp ensure_task(actor, %{kind: :payment} = proposal) do
    with {:ok, task} <-
           Inbox.create_task(
             %{
               tenant_id: actor.tenant.id,
               task_type: :payment_review,
               source_type: "assistant_proposal",
               source_id: proposal.id,
               title: "Review payment: #{proposal.result["customer_name"]}",
               description:
                 "#{proposal.payload["currency"]} #{proposal.payload["amount"]} on #{proposal.payload["payment_date"]}",
               metadata: %{"proposal_id" => proposal.id}
             },
             Assistant.opts(actor)
           ) do
      Store.update_proposal(
        proposal,
        %{result: Map.put(proposal.result, "task_id", task.id)},
        Assistant.opts(actor)
      )
    end
  end

  defp ensure_task(_actor, proposal), do: {:ok, proposal}

  defp resolve_task(actor, proposal) do
    case proposal.result["task_id"] do
      nil ->
        :ok

      id ->
        with {:ok, task} <- Inbox.get_task(id, Assistant.opts(actor)),
             {:ok, _} <-
               Inbox.resolve_task(task, %{resolved_by_id: actor.user.id}, Assistant.opts(actor)) do
          :ok
        end
    end
  end

  defp can_write(actor) do
    cond do
      System.get_env("BACKFILL_ASSISTANT_WRITES_DISABLED") == "true" -> {:error, :writes_disabled}
      Permissions.has_permission?(actor, "finance:write") -> :ok
      true -> {:error, :forbidden}
    end
  end

  defp workflow_opts(actor, action, key, target \\ nil) do
    provenance = [
      surface: :ui,
      action: action,
      idempotency_key: key,
      executor_id: __MODULE__ |> to_string()
    ]

    provenance =
      if target, do: Keyword.put(provenance, :target_document_id, target), else: provenance

    Assistant.opts(actor) ++
      [
        actor_provenance: provenance,
        quarantine?: false,
        reactor_async?: false,
        workflow_tracking?: false
      ]
  end

  defp transaction(actor, fun) do
    result =
      Repo.transaction(fn ->
        Repo.put_tenant(actor.tenant.id)

        case fun.() do
          {:ok, value} -> value
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    if match?({:ok, _}, result),
      do:
        Phoenix.PubSub.broadcast(
          Backfill.PubSub,
          "inbox:#{actor.tenant.id}",
          {:inbox_updated, nil}
        )

    case result do
      {:ok, %Proposal{} = proposal} ->
        Phoenix.PubSub.broadcast(
          Backfill.PubSub,
          Runtime.proposal_topic(actor, proposal.conversation_id),
          {:assistant_proposal_changed, proposal.conversation_id, proposal.id}
        )

      _ ->
        :ok
    end

    result
  end
end
