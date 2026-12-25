# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Workspace.Change do
  @moduledoc false

  import Ecto.Query
  alias Backfill.Domains.{Finance, Inbox}
  alias Backfill.{FinancialProposals, Repo}

  alias Backfill.FinancialProposals.{
    Deposit,
    Evidence,
    External,
    InvoiceImport,
    Journal,
    Payment,
    ReviewAccess
  }

  alias Backfill.FinancialProposals.Workspace.Store
  alias Backfill.Matching.InvoiceMatcher
  alias Backfill.Platform.ConnectionDefaults

  alias Backfill.Resources.Finance.{
    Account,
    BankAccount,
    BankTransaction,
    Customer,
    Invoice,
    Proposal
  }

  alias Backfill.Resources.Tenant

  @actions %{
    invoice_import: "import_invoice",
    payment: "record_payment",
    journal_entry: "create_journal",
    bank_category: "categorize",
    bank_deposit: "apply_deposit"
  }
  @kinds Map.new(@actions, fn {kind, action} -> {action, kind} end)
  @statuses %{draft: "pending_review", complete: "applied", dismissed: "dismissed"}
  @invalid {:error, :invalid_proposal}

  def view(p, outcomes) do
    outcome = outcomes[p.id] || %{}

    status =
      if p.status == :draft, do: outcome["status"] || "pending_review", else: @statuses[p.status]

    %{
      id: p.id,
      action: Map.fetch!(@actions, p.kind),
      status: status,
      revision: p.digest,
      payload: p.payload,
      customer_id:
        if(p.kind == :invoice_import, do: p.payload["customer_id"], else: p.result["customer_id"]),
      customer_name: p.result["customer_name"],
      item_names: p.result["item_names"],
      document_id: p.result["document_id"],
      draft_key: draft_key(p),
      original_accounts: p.result["original_accounts"],
      evidence: source(p),
      message: message(p, status)
    }
  end

  # A client can identify its own drafts after a disconnect. This correlation
  # field is never a record selector or an authorization credential.
  defp draft_key(%{
         origin: :operator,
         command_key: "operator:" <> <<_::binary-size(36), ":", key::binary>>
       }),
       do: key

  defp draft_key(_), do: nil

  defp message(%{result: %{"posting" => "pending_approval"}}, _),
    do: "Invoice created. Company approval is still required."

  defp message(%{result: %{"posting" => "processing"}}, _),
    do: "Document saved. Check ledger posting separately."

  defp message(%{kind: :bank_category}, "applied"), do: "Categorized. Withdrawal remains pending."
  defp message(%{kind: :journal_entry}, "applied"), do: "Posted."
  defp message(_, "held"), do: "The reviewed state or a prerequisite changed. Preview again."
  defp message(_, "failed"), do: "No change committed. Review the item before retrying."
  defp message(_, _), do: nil

  defp source(%{evidence: %{"attachments" => [ref]}}),
    do: Map.take(ref, ~w(filename content_type sha256))

  defp source(_), do: nil

  def evidence(actor, p) do
    case Evidence.verify(p, actor) do
      {:ok, {_, bytes}} -> {:ok, Map.put(source(p), "base64_content", Base.encode64(bytes))}
      _ -> {:error, :invalid_evidence}
    end
  end

  def stage(actor, ids, %{"action" => "dismiss", "id" => id} = change)
      when map_size(change) == 2 do
    with true <- id in ids,
         {:ok, [%{status: :draft} = p]} <- Store.items(actor, [id], true),
         true <- allowed?(actor, p.kind),
         {:ok, _} <- dismiss(actor, p) do
      {:ok, ids}
    else
      _ -> {:error, :stale_proposal}
    end
  end

  def stage(actor, ids, %{"action" => "include", "id" => id} = change)
      when map_size(change) == 2 do
    with true <- Store.uuid?(id) and id not in ids,
         {:ok, [%{origin: :api, status: :draft} = p]} <- Store.items(actor, [id], true),
         true <- allowed?(actor, p.kind),
         :ok <- Store.take_claim(actor, p) do
      {:ok, ids ++ [id]}
    else
      _ -> @invalid
    end
  end

  def stage(
        actor,
        ids,
        %{"action" => "set_invoice_accounts", "id" => id, "account_ids" => accounts} = change
      )
      when map_size(change) == 3 and is_list(accounts) and length(accounts) in 1..1000 do
    with true <- id in ids and allowed?(actor, :invoice_import),
         {:ok, items} <- Store.items(actor, ids, true),
         %{status: :draft, kind: :invoice_import} = p <- Enum.find(items, &(&1.id == id)),
         true <- length(p.payload["lines"]) == length(accounts),
         true <- Enum.all?(accounts, &Store.uuid?/1),
         :ok <- revise_invoice(actor, p, items, accounts) do
      {:ok, ids}
    else
      _ -> @invalid
    end
  end

  def stage(actor, ids, %{"action" => action, "payload" => payload} = change)
      when is_map(payload) and is_map_key(@kinds, action) do
    {tag, change} = Map.pop(change, "draft_key", "")
    key = "operator:" <> Ecto.UUID.generate()

    with true <- tag == "" or (is_binary(tag) and Regex.match?(~r/\A[0-9a-f]{128}\z/, tag)),
         key = if(tag == "", do: key, else: key <> ":" <> tag),
         true <- is_nil(payload["invoice_proposal_id"]) or payload["invoice_proposal_id"] in ids,
         true <- allowed?(actor, @kinds[action]),
         true <- Map.drop(change, ~w(action payload evidence)) == %{},
         {:ok, item} <- create(actor, @kinds[action], change, key) do
      {:ok, ids ++ [item.id]}
    else
      false -> @invalid
      {:error, _} = error -> error
      _ -> @invalid
    end
  end

  def stage(_, _, _), do: @invalid

  # The source and business identity stay immutable. Only the revenue
  # accounts can change here. Revalidate them with the normal import checks.
  defp revise_invoice(actor, p, items, accounts) do
    original = Enum.map(p.payload["lines"], & &1["account_id"])
    lines = Enum.zip_with(p.payload["lines"], accounts, &Map.put(&1, "account_id", &2))

    with true <- FinancialProposals.digest(p.payload) == p.digest,
         {:ok, payload, summary} <- InvoiceImport.prepare(actor, %{p.payload | "lines" => lines}),
         result = p.result |> Map.put_new("original_accounts", original) |> Map.merge(summary),
         attrs = %{payload: payload, digest: FinancialProposals.digest(payload), result: result},
         {:ok, updated} <- Finance.update_proposal(p, attrs, FinancialProposals.opts(actor)),
         :ok <- update_review_digest(actor, p, updated.digest) do
      rebind_receipts(actor, items, p, updated)
    end
  end

  defp update_review_digest(_, %{origin: :operator}, _), do: :ok

  defp update_review_digest(actor, p, digest) do
    opts = FinancialProposals.opts(actor)

    with {:ok, task} <-
           Inbox.get_task(p.result["task_id"], Keyword.put(opts, :query, lock: :for_update)),
         true <- task.status in [:open, :in_progress] and FinancialProposals.paired?(p, task),
         metadata = Map.put(task.metadata, "digest", digest),
         {:ok, _} <- Inbox.update_task(task, %{metadata: metadata}, opts) do
      :ok
    else
      _ -> @invalid
    end
  end

  # A receipt in this same locked review can follow an account-only edit.
  # Never refresh an already stale link or reach into a different batch.
  defp rebind_receipts(actor, items, invoice, updated) do
    link = %{
      "parent_digest" => updated.digest,
      "customer_name" => updated.result["customer_name"]
    }

    items
    |> Enum.filter(
      &(&1.status == :draft and &1.kind == :payment and
          &1.payload["invoice_proposal_id"] == invoice.id)
    )
    |> Enum.reduce_while(:ok, fn payment, :ok ->
      attrs = %{result: Map.merge(payment.result, link)}

      with true <- Deposit.linked?(payment, invoice),
           {:ok, _} <- Finance.update_proposal(payment, attrs, FinancialProposals.opts(actor)) do
        {:cont, :ok}
      else
        _ -> {:halt, @invalid}
      end
    end)
  end

  defp dismiss(actor, %{origin: :api} = p),
    do: FinancialProposals.dismiss_workspace_item(actor, p.id)

  defp dismiss(actor, p),
    do: Finance.update_proposal(p, %{status: :dismissed}, FinancialProposals.opts(actor))

  defp create(actor, kind, change, key) when kind in [:invoice_import, :payment],
    do: External.stage_operator(actor, change, key)

  defp create(actor, kind, %{"payload" => input} = change, key) do
    if map_size(change) == 2 and valid?(kind, input) do
      Finance.create_proposal(
        %{
          tenant_id: actor.tenant.id,
          origin: :operator,
          proposed_by_id: actor.user.id,
          kind: kind,
          command_key: key,
          payload: input,
          digest: FinancialProposals.digest(input),
          result: %{}
        },
        FinancialProposals.opts(actor)
      )
    else
      @invalid
    end
  end

  defdelegate allowed?(actor, kind), to: ReviewAccess

  defp valid?(:journal_entry, %{"entry_date" => date, "currency" => "USD", "lines" => lines} = p) do
    Map.drop(p, ~w(entry_date memo currency lines)) == %{} and text?(p) and
      is_binary(date) and match?({:ok, %Date{year: y}} when y > 0, Date.from_iso8601(date)) and
      is_list(lines) and length(lines) in 2..100 and Enum.all?(lines, &line?/1)
  end

  defp valid?(kind, %{"currency" => "USD", "posted_at" => posted} = p)
       when kind in [:bank_category, :bank_deposit] do
    ids =
      case kind do
        :bank_category ->
          ["expense_account_id"]

        :bank_deposit ->
          [
            if(Map.has_key?(p, "invoice_id"), do: "invoice_id", else: "invoice_proposal_id"),
            "customer_id",
            "deposit_to_account_id"
          ]
      end ++ ~w(bank_transaction_id bank_account_id)

    Map.drop(p, ids ++ ~w(amount currency posted_at)) == %{} and
      Enum.all?(ids, &Store.uuid?(p[&1])) and is_binary(posted) and
      match?({:ok, _, _}, DateTime.from_iso8601(posted)) and amount?(p["amount"], kind)
  end

  defp valid?(_, _), do: false

  defp text?(p) do
    value = Map.get(p, "memo", "")
    is_binary(value) and byte_size(value) <= 4096 and not String.contains?(value, <<0>>)
  end

  defp line?(line) when is_map(line) do
    case Map.drop(line, ~w(memo account_id)) |> Map.to_list() do
      [{side, amount}] when side in ~w(debit_amount credit_amount) ->
        Store.uuid?(line["account_id"]) and text?(line) and amount?(amount, :journal_entry)

      _ ->
        false
    end
  end

  defp line?(_), do: false

  defp amount?("-" <> n, :bank_category), do: positive?(n)
  defp amount?(_, :bank_category), do: false
  defp amount?(n, _), do: positive?(n)

  defp positive?(n),
    do:
      is_binary(n) and Regex.match?(~r/\A\d{1,12}(\.\d{1,2})?\z/, n) and
        Decimal.positive?(Decimal.new(n))

  # Lock the records used by the forecast before rebuilding it. Only payment
  # and bank targets change in place. Other referenced records need share locks.
  def lock_inputs(actor, items) do
    tenant = actor.tenant.id
    field_ids = fn key -> items |> Enum.map(& &1.payload[key]) |> Enum.reject(&is_nil/1) end
    Repo.one!(from(t in Tenant, where: t.id == ^tenant, select: t.id, lock: "FOR SHARE"))
    parents = field_ids.("invoice_proposal_id")

    imports =
      Repo.all(
        from(p in Proposal,
          where: p.tenant_id == ^tenant and p.id in ^parents and p.kind == :invoice_import,
          order_by: p.id,
          lock: "FOR SHARE"
        )
      )

    invoices =
      field_ids.("invoice_id") ++
        for p <- imports, p.status == :complete, do: p.result["document_id"]

    lock(tenant, BankTransaction, field_ids.("bank_transaction_id"), :update)
    lock(tenant, BankAccount, field_ids.("bank_account_id"), :share)
    lock(tenant, Invoice, invoices, :update)

    lock(
      tenant,
      Customer,
      field_ids.("customer_id") ++ Enum.map(items, & &1.result["customer_id"]),
      :share
    )

    accounts =
      Enum.flat_map(items, fn p -> Enum.map(p.payload["lines"] || [], & &1["account_id"]) end)

    accounts =
      accounts ++
        Enum.flat_map(~w(expense_account_id deposit_to_account_id deposit_account_id), field_ids)

    Repo.all(
      from(a in Account,
        where: a.tenant_id == ^tenant and (a.id in ^accounts or not is_nil(a.slot)),
        order_by: a.id,
        select: a.id,
        lock: "FOR SHARE"
      )
    )

    :ok
  end

  defp lock(tenant, schema, ids, mode) do
    ids = Enum.reject(ids, &is_nil/1)

    query =
      from(r in schema,
        where: r.tenant_id == ^tenant and r.id in ^ids,
        order_by: r.id,
        select: r.id
      )

    Repo.all(
      if mode == :update,
        do: from(q in query, lock: "FOR UPDATE"),
        else: from(q in query, lock: "FOR SHARE")
    )
  end

  def apply_item(actor, %{origin: :api} = p),
    do: FinancialProposals.approve_workspace_item(actor, p.id, p.digest)

  def apply_item(actor, %{origin: :operator} = p) do
    with {:ok, verified} <- Evidence.verify(p, actor),
         {:ok, result} <- commit(actor, p),
         {:ok, saved} <-
           Finance.update_proposal(
             p,
             %{
               approved_by_id: actor.user.id,
               status: :complete,
               result: Map.merge(p.result, result)
             },
             FinancialProposals.opts(actor)
           ),
         :ok <- Evidence.attach(saved, actor, verified) do
      {:ok, saved}
    end
  end

  defp commit(actor, %{kind: :invoice_import} = p), do: InvoiceImport.commit(p, actor)
  defp commit(actor, %{kind: :payment} = p), do: Deposit.commit(p, actor)

  defp commit(actor, %{kind: :journal_entry} = p) do
    actor = %{actor | bookkeeping_operation: :reviewed_journal}

    with {:ok, payload, result} <- Journal.prepare(actor, p.payload, p.command_key) do
      Journal.commit(%{p | payload: payload, result: result}, actor)
    end
  end

  defp commit(actor, %{kind: kind, payload: input} = p)
       when kind in [:bank_deposit, :bank_category] do
    with {:ok, txn} <-
           Ash.get(BankTransaction, input["bank_transaction_id"], FinancialProposals.opts(actor)) do
      bank_action(actor, txn, p)
    end
  end

  defp bank_action(actor, txn, %{kind: :bank_category, payload: input}) do
    attrs = %{expense_account_id: input["expense_account_id"], transaction_type: "expense"}

    with {:ok, updated} <-
           Ash.update(txn, attrs, [action: :categorize] ++ FinancialProposals.opts(actor)) do
      {:ok, %{"document_id" => updated.id, "state" => "categorized"}}
    end
  end

  defp bank_action(actor, txn, %{kind: :bank_deposit, payload: input} = p) do
    invoice_id =
      input["invoice_id"] ||
        Deposit.parent(actor.tenant.id, nil, input["invoice_proposal_id"]).result["document_id"]

    opts = [
      actor: actor,
      surface: :ui,
      executor_id: to_string(__MODULE__),
      correlation_id: p.id,
      idempotency_scope: "proposal:apply-payment",
      idempotency_key: p.command_key,
      categorization: %{customer_id: input["customer_id"]}
    ]

    date = txn.posted_at |> DateTime.to_date() |> Date.to_iso8601()
    receipt = Map.put(input, "payment_date", date)

    with :ok <- Payment.check_duplicate(actor, input["customer_id"], receipt, :commit),
         # A company's first native payment may be this one.
         _ = ConnectionDefaults.ensure_api_connection_id!(actor.tenant),
         {:ok, payment} <-
           InvoiceMatcher.link_to_invoice(
             txn,
             actor.tenant,
             %{invoice_id => Decimal.new(input["amount"])},
             opts
           ) do
      {:ok,
       %{
         "document_id" => payment.document_id,
         "invoice_id" => invoice_id,
         "state" => "recorded",
         "posting" => "processing"
       }}
    end
  end
end
