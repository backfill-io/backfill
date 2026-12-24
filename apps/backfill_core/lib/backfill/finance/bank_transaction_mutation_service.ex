# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

# This cohesive boundary keeps lock ordering, evidence validation, and rollback stages explicit.
# credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
# credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
# credo:disable-for-this-file Credo.Check.Refactor.Nesting

defmodule Backfill.Finance.BankTransactionMutationService do
  @moduledoc """
  Authenticated posting, application, and unpost boundary for bank transactions.

  Suggestions may choose what the UI displays, but only the explicit selection
  passed to this service becomes authority. Every accepted command is bound to a
  server-authored actor/job group, exact BankTransaction head, UUID Account reads,
  selected resource heads and stable allocation/item identity. The selected GL
  resource stays the single ResourceWriter root; `BankTransactionMutationCompanion`
  owns the atomic bank projection and attempt.

  Standard Expense posting creates a new Expense and a `:causes` edge; unpost
  updates that exact Expense with semantic void, producing its tombstone. An
  explicitly selected existing Expense is instead an exact-head update with a
  `:matches` edge; unpost removes only the authenticated bank-match metadata.
  Neither shape has an application child.
  """

  import Ecto.Query

  alias Backfill.Actor
  alias Backfill.Domains.Banking
  alias Backfill.Finance.BankTransactionSuccessorService
  alias Backfill.Inbound.Finance.{BillPaymentWorkflow, ExpenseWorkflow, PaymentWorkflow}
  alias Backfill.Platform.ConnectionDefaults

  alias Backfill.Provenance.{
    BankTransactionMutationAttempt,
    BankTransactionMutationCompanion,
    BillPaymentApplication,
    Digest,
    PaymentApplication,
    ResourcePropagation,
    ResourceWriter,
    StoredIntegrity
  }

  alias Backfill.Provenance.Specs.{BillPayment, Expense, Payment}
  alias Backfill.Repo
  alias Backfill.Resources.{DocumentEdge, LedgerMutationGroup}

  alias Backfill.Resources.Finance.{
    Account,
    BankAccount,
    BankTransaction,
    Invoice,
    VendorBill
  }

  require Ash.Query

  @expense_types ~w(expense credit_card_charge bank_fee refund credit_card_credit)
  @deposit_types ~w(deposit)
  @transfer_types ~w(transfer_in transfer_out credit_card_payment)
  @categorization_fields ~w(
    category transaction_type expense_account_id revenue_account_id transfer_account_id
    customer_id vendor_id
  )

  @doc "Posts an already categorized transaction through its registered target workflow."
  def post(%BankTransaction{} = transaction, tenant, opts) when is_list(opts) do
    categorization = categorization_from_transaction(transaction)
    execute_post(transaction, categorization, :standard, tenant, opts)
  end

  @doc "Atomically applies explicit categorization and posts the selected transaction."
  def categorize_and_post(%BankTransaction{} = transaction, params, tenant, opts)
      when is_map(params) and is_list(opts) do
    categorization = normalize_categorization(params)
    execute_post(transaction, categorization, :standard, tenant, opts)
  end

  @doc "Identifies the receipt for this bank transaction and its current posting cycle."
  def invoice_payment_source_id(%BankTransaction{} = transaction),
    do: posting_source_id(transaction, "payment")

  @doc "Applies a bank receipt to the explicitly selected Invoice allocations."
  def apply_to_invoices(%BankTransaction{} = transaction, allocations, tenant, opts)
      when is_map(allocations) and is_list(opts) do
    categorization =
      opts
      |> Keyword.get(:categorization, %{})
      |> normalize_categorization()
      |> Map.put("transaction_type", "invoice_payment")

    execute_post(transaction, categorization, {:invoices, allocations}, tenant, opts)
  end

  @doc "Applies a bank outflow to one explicitly selected VendorBill."
  def apply_to_vendor_bill(%BankTransaction{} = transaction, vendor_bill_id, amount, tenant, opts)
      when is_binary(vendor_bill_id) and is_list(opts) do
    categorization =
      opts
      |> Keyword.get(:categorization, %{})
      |> normalize_categorization()
      |> Map.put("transaction_type", "bill_payment")

    execute_post(
      transaction,
      categorization,
      {:vendor_bill, vendor_bill_id, amount},
      tenant,
      opts
    )
  end

  @doc "Links a bank outflow to one explicitly selected existing Expense."
  def apply_to_expense(%BankTransaction{} = transaction, expense_id, tenant, opts)
      when is_binary(expense_id) and is_list(opts) do
    categorization =
      opts
      |> Keyword.get(:categorization, %{})
      |> normalize_categorization()
      |> Map.put("transaction_type", "bill_payment")

    execute_post(transaction, categorization, {:expense, expense_id}, tenant, opts)
  end

  @doc "Reverses exactly the active persisted posting attempt and its target root."
  def unpost(%BankTransaction{} = transaction, tenant, opts) when is_list(opts) do
    opts = Keyword.put_new(opts, :idempotency_key, cycle_idempotency_key(transaction, :unpost))

    with :ok <- validate_tenant(transaction, tenant),
         {:ok, retry} <- accepted_unpost_retry(transaction, tenant, opts) do
      unpost_or_retry(retry, transaction, tenant, opts)
    end
  end

  defp unpost_or_retry(retry, _transaction, _tenant, _opts) when not is_nil(retry),
    do: {:ok, retry}

  defp unpost_or_retry(nil, transaction, tenant, opts) do
    with {:ok, prior} <- active_post_attempt(tenant.id, transaction),
         {:ok, plan} <- reversal_plan(transaction, prior, tenant, opts),
         plan = Map.put(plan, :request_identity, reversal_identity(prior)),
         {:ok, context} <- command_context(plan, transaction, :unpost, tenant, opts),
         :ok <- validate_persisted_group(context),
         item <- item_authority(transaction, plan, opts),
         {:ok, retry} <- accepted_retry(context, item, transaction, :unpost) do
      execute_unpost_retry(retry, transaction, plan, context, item, prior, tenant, opts)
    end
  end

  defp execute_unpost_retry(retry, _transaction, _plan, _context, _item, _prior, _tenant, _opts)
       when not is_nil(retry),
       do: {:ok, retry}

  defp execute_unpost_retry(nil, transaction, plan, context, item, prior, tenant, opts) do
    execute_plan(
      transaction,
      plan,
      context,
      item,
      tenant,
      Keyword.put(opts, :reverses_attempt, prior)
    )
  end

  @doc """
  Posts a caller-ordered batch while binding every item and the exact order.

  An optional `:progress_pid` receives `{:bank_transaction_posting, pid, current, total}`
  as each item starts, including retries. Positions start at one. Only the return
  value confirms that the group has been finalized.
  """
  def post_batch(transactions, tenant, opts) when is_list(transactions) and is_list(opts) do
    opts = Keyword.put_new(opts, :idempotency_key, batch_idempotency_key(transactions, :post))

    with :ok <- validate_batch(transactions),
         {:ok, plans} <- build_batch_plans(transactions, tenant, opts),
         {:ok, {context, batch_authority}} <-
           batch_context(plans, transactions, :post, tenant, opts),
         :ok <- validate_persisted_group(context) do
      plans
      |> Enum.with_index()
      |> process_post_batch_items(batch_state(context, batch_authority, tenant, opts, plans))
      |> finalize_batch(context)
    end
  end

  @doc "Unposts a caller-ordered batch from each item's exact persisted posting attempt."
  def unpost_batch(transactions, tenant, opts) when is_list(transactions) and is_list(opts) do
    opts = Keyword.put_new(opts, :idempotency_key, batch_idempotency_key(transactions, :unpost))

    with :ok <- validate_batch(transactions),
         {:ok, plans} <- build_reversal_batch_plans(transactions, tenant, opts),
         {:ok, {context, batch_authority}} <-
           batch_context(plans, transactions, :unpost, tenant, opts),
         :ok <- validate_persisted_group(context) do
      plans
      |> Enum.with_index()
      |> process_unpost_batch_items(batch_state(context, batch_authority, tenant, opts, plans))
      |> finalize_batch(context)
    end
  end

  defp batch_state(context, authority, tenant, opts, plans),
    do: {context, authority, tenant, opts, length(plans), []}

  defp process_post_batch_items(
         items,
         {context, authority, tenant, opts, size, results}
       ),
       do: process_post_batch_items(items, context, authority, tenant, opts, size, results)

  defp process_unpost_batch_items(
         items,
         {context, authority, tenant, opts, size, results}
       ),
       do: process_unpost_batch_items(items, context, authority, tenant, opts, size, results)

  defp process_post_batch_items([], _context, _authority, _tenant, _opts, _size, results),
    do: {:ok, results}

  defp process_post_batch_items(
         [{{transaction, plan}, position} | rest],
         context,
         authority,
         tenant,
         opts,
         size,
         results
       ) do
    if is_pid(opts[:progress_pid]) do
      send(opts[:progress_pid], {:bank_transaction_posting, self(), position + 1, size})
    end

    item_opts = batch_item_opts(opts, transaction, position, size, authority)
    item = item_authority(transaction, plan, item_opts)
    retry = accepted_retry(context, item, transaction, :post)

    continue_post_batch_item(
      retry,
      rest,
      transaction,
      plan,
      context,
      item,
      authority,
      tenant,
      item_opts,
      opts,
      size,
      results
    )
  end

  defp continue_post_batch_item(
         {:ok, nil},
         rest,
         transaction,
         plan,
         context,
         item,
         authority,
         tenant,
         item_opts,
         opts,
         size,
         results
       ) do
    result = execute_plan(transaction, plan, context, item, tenant, item_opts)
    continue_post_batch_result(result, rest, context, authority, tenant, opts, size, results)
  end

  defp continue_post_batch_item(
         {:ok, result},
         rest,
         _transaction,
         _plan,
         context,
         _item,
         authority,
         tenant,
         _item_opts,
         opts,
         size,
         results
       ) do
    process_post_batch_items(rest, context, authority, tenant, opts, size, [result | results])
  end

  defp continue_post_batch_item(
         {:error, reason},
         _rest,
         _transaction,
         _plan,
         _context,
         _item,
         _authority,
         _tenant,
         _item_opts,
         _opts,
         _size,
         results
       ),
       do: {:error, reason, Enum.reverse(results)}

  defp continue_post_batch_result(
         {:ok, result},
         rest,
         context,
         authority,
         tenant,
         opts,
         size,
         results
       ) do
    process_post_batch_items(rest, context, authority, tenant, opts, size, [result | results])
  end

  defp continue_post_batch_result(
         {:error, reason},
         _rest,
         _context,
         _authority,
         _tenant,
         _opts,
         _size,
         results
       ),
       do: {:error, reason, Enum.reverse(results)}

  defp process_unpost_batch_items([], _context, _authority, _tenant, _opts, _size, results),
    do: {:ok, results}

  defp process_unpost_batch_items(
         [{{transaction, plan, prior, accepted}, position} | rest],
         context,
         authority,
         tenant,
         opts,
         size,
         results
       ) do
    item_opts =
      opts
      |> batch_item_opts(transaction, position, size, authority)
      |> maybe_put(:reverses_attempt, prior)

    item = item_authority(transaction, plan, item_opts)
    retry = batch_unpost_retry(accepted, context, item, transaction)

    continue_unpost_batch_item(
      accepted,
      retry,
      rest,
      transaction,
      plan,
      context,
      item,
      authority,
      tenant,
      item_opts,
      opts,
      size,
      results
    )
  end

  defp batch_unpost_retry(nil, _context, _item, _transaction), do: {:ok, nil}

  defp batch_unpost_retry(_accepted, context, item, transaction),
    do: accepted_retry(context, item, transaction, :unpost)

  defp continue_unpost_batch_item(
         nil,
         {:ok, nil},
         rest,
         transaction,
         plan,
         context,
         item,
         authority,
         tenant,
         item_opts,
         opts,
         size,
         results
       ) do
    result = execute_plan(transaction, plan, context, item, tenant, item_opts)
    continue_unpost_batch_result(result, rest, context, authority, tenant, opts, size, results)
  end

  defp continue_unpost_batch_item(
         %BankTransactionMutationAttempt{},
         {:ok, nil},
         _rest,
         _transaction,
         _plan,
         _context,
         _item,
         _authority,
         _tenant,
         _item_opts,
         _opts,
         _size,
         results
       ),
       do: {:error, :bank_transaction_batch_retry_attempt_missing, Enum.reverse(results)}

  defp continue_unpost_batch_item(
         %BankTransactionMutationAttempt{},
         {:ok, result},
         rest,
         _transaction,
         _plan,
         context,
         _item,
         authority,
         tenant,
         _item_opts,
         opts,
         size,
         results
       ) do
    process_unpost_batch_items(rest, context, authority, tenant, opts, size, [result | results])
  end

  defp continue_unpost_batch_item(
         _accepted,
         {:error, reason},
         _rest,
         _transaction,
         _plan,
         _context,
         _item,
         _authority,
         _tenant,
         _item_opts,
         _opts,
         _size,
         results
       ),
       do: {:error, reason, Enum.reverse(results)}

  defp continue_unpost_batch_result(
         {:ok, result},
         rest,
         context,
         authority,
         tenant,
         opts,
         size,
         results
       ) do
    process_unpost_batch_items(rest, context, authority, tenant, opts, size, [result | results])
  end

  defp continue_unpost_batch_result(
         {:error, reason},
         _rest,
         _context,
         _authority,
         _tenant,
         _opts,
         _size,
         results
       ),
       do: {:error, reason, Enum.reverse(results)}

  defp batch_item_opts(opts, transaction, position, size, authority) do
    opts
    |> Keyword.put(:item_key, "#{position}:#{transaction.id}")
    |> Keyword.put(:item_position, position)
    |> Keyword.put(:batch_size, size)
    |> Keyword.put(:batch_authority, authority)
    |> Keyword.put(:finalize_mutation_group?, false)
  end

  defp finalize_batch({:ok, results}, context) do
    with {:ok, _group} <- ResourceWriter.finalize_group(context, :committed) do
      {:ok, Enum.reverse(results)}
    end
  end

  defp finalize_batch({:error, reason, completed}, _context),
    do: {:error, {:bank_transaction_batch_failed, reason, completed}}

  defp execute_post(transaction, categorization, selection, tenant, opts) do
    with :ok <- validate_tenant(transaction, tenant),
         {:ok, accepted} <-
           accepted_post_retry(transaction, categorization, selection, tenant, opts) do
      if accepted do
        {:ok, accepted}
      else
        execute_new_post(transaction, categorization, selection, tenant, opts)
      end
    end
  end

  defp execute_new_post(transaction, categorization, selection, tenant, opts) do
    with {:ok, plan} <- posting_plan(transaction, categorization, selection, tenant, opts),
         plan = Map.put(plan, :request_identity, selection_identity(selection)),
         {:ok, context} <- command_context(plan, transaction, :post, tenant, opts),
         :ok <- validate_persisted_group(context),
         item <- item_authority(transaction, plan, opts),
         {:ok, retry} <- accepted_retry(context, item, transaction, :post) do
      if retry do
        {:ok, retry}
      else
        execute_plan(transaction, plan, context, item, tenant, opts)
      end
    end
  end

  defp accepted_post_retry(transaction, categorization, selection, tenant, opts) do
    actor = Keyword.get(opts, :actor)
    surface = Keyword.get(opts, :surface, :ui)

    if match?(%Actor{}, actor) and surface in [:ui, :api, :mcp] do
      scope = Keyword.get(opts, :idempotency_scope, "bank-transaction:#{surface}:post")

      case post_retry_authority(transaction, selection, tenant.id, surface, scope, opts) do
        nil ->
          {:ok, nil}

        {key, group, attempt} ->
          with {:ok, reference} <- retry_reference(attempt.target_document_type),
               {:ok, context_action} <- retry_context_action(attempt),
               {:ok, context} <-
                 ResourcePropagation.actor_context(
                   reference,
                   actor,
                   surface,
                   context_action,
                   key,
                   executor_id:
                     Keyword.get(
                       opts,
                       :executor_id,
                       "Backfill.Finance.BankTransactionMutationService"
                     ),
                   idempotency_scope: scope,
                   correlation_id: Keyword.get(opts, :correlation_id, group.correlation_id)
                 ),
               true <- BankTransactionMutationAttempt.valid_authority?(attempt),
               state = attempt.authority["state"],
               true <- state["group"] == BankTransactionMutationCompanion.group_authority(context),
               true <- categorization_matches?(state["categorization"], categorization),
               true <- get_in(state, ["item", "selection"]) == selection_identity(selection),
               true <-
                 BankTransactionMutationCompanion.bank_head(transaction) in [
                   state["bank_head"],
                   attempt.result_bank_head
                 ],
               {:ok, current} <- current_bank_transaction(attempt),
               true <-
                 attempt.result_bank_head == BankTransactionMutationCompanion.bank_head(current),
               true <- accepted_account_dependencies?(attempt, current),
               true <- active_attempt_edge?(attempt, :post),
               true <- active_application_projection?(attempt, :post),
               true <- active_attempt_target?(attempt) do
            accepted_result(attempt, current)
            |> case do
              {:ok, result} -> {:ok, result}
              {:error, _reason} = error -> error
            end
          else
            nil -> {:error, :bank_transaction_retry_attempt_missing}
            false -> {:error, :bank_transaction_retry_authority_mismatch}
            {:error, _reason} = error -> error
            _invalid -> {:error, :bank_transaction_retry_authority_mismatch}
          end
      end
    else
      {:ok, nil}
    end
  end

  defp post_retry_authority(transaction, selection, tenant_id, surface, scope, opts) do
    case Keyword.get(opts, :idempotency_key) do
      key when is_binary(key) ->
        {stored_scope, key_hash} = Digest.idempotency(scope, key)

        with %LedgerMutationGroup{} = group <- mutation_group(tenant_id, stored_scope, key_hash),
             %BankTransactionMutationAttempt{} = attempt <-
               group_attempt(tenant_id, group.id, transaction.id, :post) do
          {key, group, attempt}
        else
          _missing -> nil
        end

      nil ->
        attempt_id = get_in(transaction.metadata || %{}, ["bank_mutation_attempt_id"])

        with id when is_binary(id) <- attempt_id,
             %BankTransactionMutationAttempt{} = attempt <- posting_attempt(tenant_id, id),
             true <- attempt.action == :post and attempt.bank_transaction_id == transaction.id,
             state when is_map(state) <- attempt.authority["state"],
             target_locator when is_map(target_locator) <- state["target_locator"],
             key =
               Digest.component("bank-command-identity", %{
                 "action" => "post",
                 "bank_transaction_id" => transaction.id,
                 "predecessor_attempt_id" =>
                   get_in(transaction.metadata || %{}, ["bank_unpost_attempt_id"]),
                 "request" => selection_identity(selection),
                 "surface" => Atom.to_string(surface),
                 "target_locator" => target_locator
               }),
             {stored_scope, key_hash} = Digest.idempotency(scope, key),
             %LedgerMutationGroup{id: group_id} = group <-
               mutation_group(tenant_id, stored_scope, key_hash),
             true <- group_id == attempt.mutation_group_id do
          {key, group, attempt}
        else
          _missing_or_invalid -> nil
        end

      _invalid ->
        nil
    end
  end

  defp categorization_matches?(stored, requested) when is_map(stored) and is_map(requested) do
    Enum.all?(requested, fn
      {_key, nil} -> true
      {key, value} -> Map.get(stored, key) == value
    end)
  end

  defp categorization_matches?(_stored, _requested), do: false

  defp retry_context_action(attempt) do
    case get_in(attempt.authority, ["state", "command_action"]) do
      "create" -> {:ok, :create}
      "update" -> {:ok, :update}
      _invalid -> {:error, :bank_transaction_retry_command_action_invalid}
    end
  end

  defp posting_attempt(tenant_id, id) do
    Repo.with_tenant(tenant_id, fn ->
      BankTransactionMutationAttempt
      |> where(
        [attempt],
        attempt.tenant_id == ^tenant_id and attempt.id == ^id
      )
      |> Repo.one()
    end)
  end

  defp execute_plan(transaction, plan, context, item, tenant, opts) do
    with {:ok, predecessor_attempt} <-
           posting_predecessor(transaction, plan.bank_action, tenant.id) do
      do_execute_plan(
        transaction,
        plan,
        context,
        item,
        tenant,
        Keyword.put(opts, :predecessor_attempt, predecessor_attempt)
      )
    end
  end

  defp do_execute_plan(transaction, plan, context, item, tenant, opts) do
    inner = application_companion(plan, context, opts)

    authority = %{
      "account_reads" => plan.account_reads,
      "bank_account_read" => plan.bank_account_read,
      "bank_head" => BankTransactionMutationCompanion.bank_head(transaction),
      "categorization" => plan.categorization,
      "item" => item,
      "resource_heads" => plan.resource_heads,
      "successor_authority" => Map.get(plan, :successor_authority),
      "target" => plan.target
    }

    companion =
      BankTransactionMutationCompanion.new(
        context,
        plan.bank_action,
        plan.spec,
        authority,
        command_action: plan.command_action,
        application_payload: plan.payload,
        edge_identity: plan.edge_identity,
        fault_stage: Keyword.get(opts, :fault_stage),
        inner_companion: inner,
        item_key: item["item_key"],
        predecessor_attempt: Keyword.get(opts, :predecessor_attempt),
        reverses_attempt: Keyword.get(opts, :reverses_attempt),
        semantic_action: plan.semantic_action,
        target_locator: plan.target_locator
      )

    event_key = "#{context.idempotency_key}:item:#{item["item_key"]}:#{plan.bank_action}"

    event_opts =
      []
      |> maybe_put(:target_document_id, plan.target_document_id)

    with {:ok, event} <-
           ResourcePropagation.event_context(
             plan.reference,
             context,
             plan.payload,
             event_key,
             event_opts
           ),
         {:ok, result} <-
           plan.workflow.process(
             tenant,
             plan.payload,
             actor: Keyword.get(opts, :actor),
             atomic_companion: companion,
             atomic_companion_evidence: companion.source_evidence,
             command_action: plan.command_action,
             default_connection?: false,
             finalize_mutation_group?: Keyword.get(opts, :finalize_mutation_group?, true),
             mutation_context: context,
             mutation_event: event,
             quarantine?: false,
             reactor_async?: false,
             semantic_action: plan.semantic_action,
             workflow_tracking?: false
           ),
         {:ok, updated} <-
           Banking.get_bank_transaction(transaction.id,
             tenant: tenant.id,
             actor: Keyword.get(opts, :actor)
           ),
         {:ok, linked_document} <-
           Ash.get(plan.spec.resource(), result.document_id,
             tenant: tenant.id,
             actor: Keyword.get(opts, :actor)
           ) do
      {:ok,
       %{
         bank_transaction: updated,
         document_id: result.document_id,
         document_type: result.document_type,
         linked_document: linked_document,
         mutation_group_id: result.mutation_group_id,
         mutation_id: result.mutation_id,
         version_id: result.document_version_id
       }}
    end
  end

  defp posting_plan(transaction, categorization, :standard, tenant, opts) do
    case categorization["transaction_type"] do
      type when type in @expense_types ->
        expense_plan(transaction, categorization, tenant, opts)

      type when type in @deposit_types ->
        deposit_plan(transaction, categorization, tenant, opts)

      type when type in @transfer_types ->
        transfer_plan(transaction, categorization, tenant, opts)

      _type ->
        {:error, :bank_transaction_posting_target_required}
    end
  end

  defp posting_plan(transaction, categorization, {:invoices, allocations}, tenant, opts),
    do: invoice_plan(transaction, categorization, allocations, tenant, opts)

  defp posting_plan(
         transaction,
         categorization,
         {:vendor_bill, vendor_bill_id, amount},
         tenant,
         opts
       ),
       do:
         vendor_bill_plan(
           transaction,
           categorization,
           vendor_bill_id,
           amount,
           tenant,
           opts
         )

  defp posting_plan(transaction, categorization, {:expense, expense_id}, tenant, opts),
    do: existing_expense_plan(transaction, categorization, expense_id, tenant, opts)

  defp expense_plan(transaction, categorization, tenant, opts) do
    with :ok <-
           validate_expense_direction(transaction, categorization["transaction_type"]),
         {:ok, bank_account, bank_account_read} <- bank_account(transaction, tenant.id),
         {:ok, account_reads} <-
           account_reads(
             tenant.id,
             [bank_account.gl_account_id, categorization["expense_account_id"]]
           ),
         {:ok, connection_id} <- ConnectionDefaults.api_connection_id(tenant) do
      source_id = posting_source_id(transaction, "expense")

      payload = %{
        "source_system" => "bank_transaction",
        "connection_id" => connection_id,
        "source_id" => source_id,
        "expense_id" => source_id,
        "amount" => decimal(transaction.amount),
        "currency" => transaction.currency,
        "expense_date" => DateTime.to_date(transaction.posted_at),
        "description" => transaction.description || categorization["category"],
        "approval_status" => "approved",
        "transaction_type" =>
          if(categorization["transaction_type"] in ["refund", "credit_card_credit"],
            do: "refund",
            else: "expense"
          ),
        "vendor_id" => categorization["vendor_id"],
        "expense_account_id" => categorization["expense_account_id"],
        "payment_account_id" => bank_account.gl_account_id,
        "metadata" => %{}
      }

      bind_post_target(
        transaction,
        categorization,
        tenant,
        opts,
        :expense,
        Expense,
        ExpenseWorkflow,
        payload,
        bank_account_read,
        account_reads,
        [],
        :causes,
        "expense"
      )
    end
  end

  defp deposit_plan(transaction, categorization, tenant, opts) do
    spec = Module.concat(Backfill.Provenance.Specs, Deposit)
    workflow = Module.concat(Backfill.Inbound.Finance, DepositWorkflow)

    with :ok <- ensure_module(spec, :deposit_provenance_not_activated),
         :ok <- require_transaction_direction(transaction, :inflow),
         {:ok, bank_account, bank_account_read} <- bank_account(transaction, tenant.id),
         {:ok, account_reads} <-
           account_reads(
             tenant.id,
             [bank_account.gl_account_id, categorization["revenue_account_id"]]
           ),
         {:ok, connection_id} <- ConnectionDefaults.api_connection_id(tenant) do
      source_id = posting_source_id(transaction, "deposit")
      allocation_id = Digest.component("bank-deposit-line", source_id)

      payload = %{
        "source_system" => "bank_transaction",
        "connection_id" => connection_id,
        "source_id" => source_id,
        "document_number" => "BANK-#{transaction.id}",
        "status" => "deposited",
        "currency" => transaction.currency,
        "total_amount" => decimal(transaction.amount),
        "deposit_date" => DateTime.to_date(transaction.posted_at),
        "memo" => transaction.description,
        "deposit_to_account_id" => bank_account.gl_account_id,
        "lines" => [
          %{
            "line_key" => allocation_id,
            "source_document_type" => "other",
            "source_document_id" => nil,
            "amount" => decimal(transaction.amount),
            "account_id" => categorization["revenue_account_id"],
            "description" => transaction.description
          }
        ],
        "metadata" => %{}
      }

      bind_post_target(
        transaction,
        categorization,
        tenant,
        opts,
        :deposit,
        spec,
        workflow,
        payload,
        bank_account_read,
        account_reads,
        [],
        :causes,
        "deposit"
      )
    else
      {:error, _reason} = error -> error
    end
  end

  defp transfer_plan(transaction, categorization, tenant, opts) do
    spec = Module.concat(Backfill.Provenance.Specs, BankTransfer)
    workflow = Module.concat(Backfill.Inbound.Finance, BankTransferWorkflow)

    with :ok <- ensure_module(spec, :bank_transfer_provenance_not_activated),
         {:ok, bank_account, bank_account_read} <- bank_account(transaction, tenant.id),
         :ok <-
           validate_transfer_direction(
             transaction,
             categorization["transaction_type"],
             bank_account
           ),
         {:ok, account_reads} <-
           account_reads(
             tenant.id,
             [bank_account.gl_account_id, categorization["transfer_account_id"]]
           ),
         :ok <- distinct_transfer_accounts(bank_account.gl_account_id, categorization),
         {:ok, connection_id} <- ConnectionDefaults.api_connection_id(tenant) do
      {from_account_id, to_account_id} =
        case {categorization["transaction_type"], bank_account.account_type} do
          {"transfer_in", _account_type} ->
            {categorization["transfer_account_id"], bank_account.gl_account_id}

          {"credit_card_payment", "credit_card"} ->
            {categorization["transfer_account_id"], bank_account.gl_account_id}

          {_outflow, _account_type} ->
            {bank_account.gl_account_id, categorization["transfer_account_id"]}
        end

      source_id = posting_source_id(transaction, "transfer")

      payload = %{
        "source_system" => "bank_transaction",
        "connection_id" => connection_id,
        "source_id" => source_id,
        "transfer_id" => source_id,
        "amount" => decimal(transaction.amount),
        "currency" => transaction.currency,
        "transfer_date" => DateTime.to_date(transaction.posted_at),
        "memo" => transaction.description,
        "from_account_id" => from_account_id,
        "to_account_id" => to_account_id,
        "status" => "draft",
        "metadata" => %{}
      }

      bind_post_target(
        transaction,
        categorization,
        tenant,
        opts,
        :bank_transfer,
        spec,
        workflow,
        payload,
        bank_account_read,
        account_reads,
        [],
        :causes,
        "bank_transfer"
      )
    else
      {:error, _reason} = error -> error
    end
  end

  defp invoice_plan(transaction, categorization, allocations, tenant, opts) do
    with true <- map_size(allocations) > 0 or {:error, :invoice_allocation_required},
         :ok <- require_transaction_direction(transaction, :inflow),
         payment_source_id = invoice_payment_source_id(transaction),
         {:ok, invoices, allocation_rows} <-
           resolve_invoice_allocations(allocations, tenant.id, payment_source_id),
         :ok <- require_full_allocation(allocation_rows, transaction.amount),
         :ok <- require_resource_currency(invoices, transaction.currency),
         {:ok, bank_account, bank_account_read} <- bank_account(transaction, tenant.id),
         {:ok, account_reads} <- account_reads(tenant.id, [bank_account.gl_account_id]),
         {:ok, resource_heads} <-
           selected_heads(tenant.id, invoices, ["finance.invoice", "invoice"]),
         {:ok, customer_id} <- one_customer(invoices),
         :ok <- validate_selected_party(categorization["customer_id"], customer_id, :customer),
         {:ok, connection_id} <- ConnectionDefaults.api_connection_id(tenant) do
      categorization =
        if is_nil(categorization["customer_id"]),
          do: Map.put(categorization, "customer_id", customer_id),
          else: categorization

      payload = %{
        "source_system" => "bank_transaction",
        "connection_id" => connection_id,
        "source_id" => payment_source_id,
        "payment_id" => payment_source_id,
        "amount" => decimal(transaction.amount),
        "currency" => transaction.currency,
        "status" => "completed",
        "payment_method" => "bank_deposit",
        "reference_number" => transaction.reference_number,
        "occurred_at" => transaction.posted_at,
        "customer_id" => customer_id,
        "deposit_to_account_id" => bank_account.gl_account_id,
        "invoice_id" => if(length(allocation_rows) == 1, do: hd(allocation_rows)["invoice_id"]),
        "allocations" => allocation_rows,
        "metadata" => %{}
      }

      bind_post_target(
        transaction,
        categorization,
        tenant,
        opts,
        :payment,
        Payment,
        PaymentWorkflow,
        payload,
        bank_account_read,
        account_reads,
        resource_heads,
        :matches,
        "payment",
        context_action: :apply,
        application_action: :apply
      )
    else
      false -> {:error, :invoice_allocation_required}
      {:error, _reason} = error -> error
    end
  end

  defp vendor_bill_plan(transaction, categorization, vendor_bill_id, amount, tenant, opts) do
    with :ok <- require_transaction_direction(transaction, :outflow),
         {:ok, bill} <- tenant_resource(VendorBill, vendor_bill_id, tenant.id),
         :ok <- require_resource_currency([bill], transaction.currency),
         {:ok, bank_account, bank_account_read} <- bank_account(transaction, tenant.id),
         {:ok, account_reads} <- account_reads(tenant.id, [bank_account.gl_account_id]),
         {:ok, resource_heads} <-
           selected_heads(tenant.id, [bill], ["finance.vendor_bill", "vendor_bill"]),
         {:ok, amount} <- positive_amount(amount),
         :ok <- require_full_application_amount(amount, transaction.amount),
         :ok <- validate_selected_party(categorization["vendor_id"], bill.vendor_id, :vendor),
         {:ok, connection_id} <- ConnectionDefaults.api_connection_id(tenant) do
      payment_date = DateTime.to_date(transaction.posted_at)
      source_id = posting_source_id(transaction, "bill-payment")

      allocation_id =
        Digest.component("bank-vendor-bill-allocation", [source_id, bill.id])

      payload = %{
        "source_system" => "bank_transaction",
        "connection_id" => connection_id,
        "source_id" => source_id,
        "payment_id" => source_id,
        "vendor_id" => bill.vendor_id,
        "bill_id" => bill.id,
        "payment_account_id" => bank_account.gl_account_id,
        "amount" => decimal(amount),
        "currency" => transaction.currency,
        "payment_date" => payment_date,
        "payment_method" => "bank",
        "status" => "completed",
        "approval_status" => "approved",
        "allocations" => [
          %{
            "allocation_id" => allocation_id,
            "bill_id" => bill.id,
            "amount" => decimal(amount),
            "allocated_on" => Date.to_iso8601(payment_date),
            "final_allocation" => false
          }
        ],
        "metadata" => %{}
      }

      categorization =
        if is_nil(categorization["vendor_id"]),
          do: Map.put(categorization, "vendor_id", bill.vendor_id),
          else: categorization

      bind_post_target(
        transaction,
        categorization,
        tenant,
        opts,
        :bill_payment,
        BillPayment,
        BillPaymentWorkflow,
        payload,
        bank_account_read,
        account_reads,
        resource_heads,
        :matches,
        "bill_payment",
        application_action: :apply
      )
    end
  end

  defp existing_expense_plan(transaction, categorization, expense_id, tenant, opts) do
    with :ok <- require_transaction_direction(transaction, :outflow),
         {:ok, expense} <-
           tenant_resource(Backfill.Resources.Finance.Expense, expense_id, tenant.id),
         :ok <- require_resource_currency([expense], transaction.currency),
         :ok <- require_exact_amount(expense.amount, transaction.amount),
         {:ok, bank_account, bank_account_read} <- bank_account(transaction, tenant.id),
         :ok <- require_exact_account(expense.payment_account_id, bank_account.gl_account_id),
         :ok <- validate_selected_party(categorization["vendor_id"], expense.vendor_id, :vendor),
         {:ok, account_reads} <- account_reads(tenant.id, [bank_account.gl_account_id]),
         {:ok, %{version: head}} <-
           StoredIntegrity.current_head(
             tenant.id,
             expense.id,
             ["finance.expense", "expense"]
           ),
         :ok <- ensure_expense_unmatched(tenant.id, expense, head.payload) do
      payload =
        head.payload
        |> Map.put("expense_id", head.payload["expense_id"] || head.payload["source_id"])
        |> Map.update("metadata", %{}, fn metadata ->
          Map.put(metadata || %{}, "bank_transaction_match", %{
            "bank_transaction_id" => transaction.id
          })
        end)

      bind_post_target(
        transaction,
        categorization,
        tenant,
        opts,
        :expense,
        Expense,
        ExpenseWorkflow,
        payload,
        bank_account_read,
        account_reads,
        [BankTransactionMutationCompanion.resource_head(head)],
        :matches,
        "expense",
        selected_document_id: expense.id
      )
    end
  end

  defp bind_post_target(
         transaction,
         categorization,
         tenant,
         _opts,
         reference,
         spec,
         workflow,
         payload,
         bank_account_read,
         account_reads,
         resource_heads,
         edge_type,
         edge_target_type,
         binding_opts \\ []
       ) do
    payload = spec.codec().normalize_payload(payload)
    payload = put_workflow_identity(payload, reference)
    locator = spec.codec().target_locator!(payload)
    selected_document_id = Keyword.get(binding_opts, :selected_document_id)

    Repo.with_tenant(tenant.id, fn ->
      located = spec.adapter().locate_document(tenant.id, locator)

      with :ok <- validate_selected_target(located, selected_document_id),
           {:ok, target_document_id, root_action, target_head} <-
             target_binding(spec, tenant.id, located) do
        resource_heads =
          resource_heads
          |> Enum.sort_by(& &1["document_id"])
          |> then(fn heads -> if(target_head, do: [target_head | heads], else: heads) end)
          |> Enum.uniq_by(&{&1["document_id"], &1["version_id"]})

        target = %{
          "document_id" => target_document_id,
          "head" => target_head,
          "mode" => Atom.to_string(root_action),
          "resource" => Atom.to_string(reference)
        }

        {:ok,
         %{
           account_reads: account_reads,
           application_action: Keyword.get(binding_opts, :application_action),
           bank_account_read: bank_account_read,
           bank_action: :post,
           categorization: categorization,
           command_action: root_action,
           context_action: Keyword.get(binding_opts, :context_action, root_action),
           edge_identity: %{
             "edge_type" => Atom.to_string(edge_type),
             "source_document_id" => transaction.id,
             "source_document_type" => "bank_transaction",
             "target_document_type" => edge_target_type,
             "target_locator" => locator
           },
           payload: payload,
           reference: reference,
           resource_heads: resource_heads,
           semantic_action: nil,
           spec: spec,
           target: target,
           target_document_id: target_document_id,
           target_locator: locator,
           workflow: workflow
         }}
      end
    end)
  end

  defp reversal_plan(transaction, prior, tenant, _opts) do
    with :ok <- validate_tenant(transaction, tenant),
         :ok <- validate_prior_attempt(prior, transaction),
         {:ok, successor_authority} <- successor_authority(prior, transaction),
         {:ok, spec, reference, workflow} <- reversal_target(prior.target_document_type),
         {:ok, %{version: head}} <-
           StoredIntegrity.current_head(
             tenant.id,
             prior.target_document_id,
             reversal_document_types(prior.target_document_type)
           ),
         true <-
           (head.id == prior.target_version_id and
              StoredIntegrity.content_hash(head) == prior.target_content_hash) or
             {:error, :bank_unpost_target_head_changed},
         {:ok, bank_account, bank_account_read} <- bank_account(transaction, tenant.id),
         {:ok, account_reads} <-
           reversal_account_reads(tenant.id, bank_account, prior, head) do
      {payload, command_action, semantic_action, application_action} =
        reversal_payload(prior, head)

      payload = spec.codec().normalize_payload(payload)
      payload = put_workflow_identity(payload, reference)
      target_locator = spec.codec().target_locator!(payload)

      {:ok,
       %{
         account_reads: account_reads,
         application_action: application_action,
         bank_account_read: bank_account_read,
         bank_action: :unpost,
         categorization: categorization_from_transaction(transaction),
         command_action: command_action,
         context_action: if(is_nil(semantic_action), do: :update, else: :void),
         edge_identity: prior.authority["state"]["edge_identity"],
         payload: payload,
         reference: reference,
         resource_heads: [BankTransactionMutationCompanion.resource_head(head)],
         semantic_action: semantic_action,
         spec: spec,
         successor_authority: successor_authority,
         target: %{
           "document_id" => prior.target_document_id,
           "head" => BankTransactionMutationCompanion.resource_head(head),
           "mode" => "reversal",
           "resource" => Atom.to_string(reference)
         },
         target_document_id: prior.target_document_id,
         target_locator: target_locator,
         workflow: workflow
       }}
    else
      false -> {:error, :bank_unpost_target_head_changed}
      {:error, _reason} = error -> error
    end
  end

  defp reversal_payload(%{target_document_type: "finance.payment"}, head) do
    payload =
      head.payload
      |> Map.put("payment_id", head.payload["payment_id"] || head.payload["source_id"])
      |> Map.put("status", "void")

    {payload, :update, :void, :void}
  end

  defp reversal_payload(%{target_document_type: "finance.bill_payment"}, head) do
    payload =
      head.payload
      |> Map.put("payment_id", head.payload["payment_id"] || head.payload["source_id"])
      |> Map.put("status", "void")

    {payload, :update, :void, :void}
  end

  defp reversal_payload(%{target_document_type: "finance.deposit"}, head) do
    {Map.put(head.payload, "status", "void"), :void, :void, nil}
  end

  defp reversal_payload(%{target_document_type: "finance.bank_transfer"}, head) do
    {Map.put(head.payload, "status", "void"), :update, :void, nil}
  end

  defp reversal_payload(%{target_document_type: "finance.expense", authority: authority}, head) do
    matched_existing = get_in(authority, ["state", "edge_identity", "edge_type"]) == "matches"

    payload =
      Map.put(
        head.payload,
        "expense_id",
        head.payload["expense_id"] || head.payload["source_id"]
      )

    if matched_existing do
      {Map.update(payload, "metadata", %{}, &Map.delete(&1 || %{}, "bank_transaction_match")),
       :update, nil, nil}
    else
      {Map.put(payload, "approval_status", "void"), :update, :void, nil}
    end
  end

  defp reversal_target("finance.payment"),
    do: {:ok, Payment, :payment, PaymentWorkflow}

  defp reversal_target("finance.bill_payment"),
    do: {:ok, BillPayment, :bill_payment, BillPaymentWorkflow}

  defp reversal_target("finance.expense"),
    do: {:ok, Expense, :expense, ExpenseWorkflow}

  defp reversal_target("finance.deposit") do
    {:ok, Module.concat(Backfill.Provenance.Specs, Deposit), :deposit,
     Module.concat(Backfill.Inbound.Finance, DepositWorkflow)}
  end

  defp reversal_target("finance.bank_transfer") do
    {:ok, Module.concat(Backfill.Provenance.Specs, BankTransfer), :bank_transfer,
     Module.concat(Backfill.Inbound.Finance, BankTransferWorkflow)}
  end

  defp reversal_target(_type), do: {:error, :bank_unpost_target_not_registered}

  defp reversal_document_types("finance.payment"), do: ["finance.payment", "payment"]

  defp reversal_document_types("finance.bill_payment"),
    do: ["finance.bill_payment", "bill_payment"]

  defp reversal_document_types("finance.expense"), do: ["finance.expense", "expense"]
  defp reversal_document_types("finance.deposit"), do: ["finance.deposit", "deposit"]

  defp reversal_document_types("finance.bank_transfer"),
    do: ["finance.bank_transfer", "bank_transfer"]

  defp command_context(plan, transaction, action, _tenant, opts) do
    with {:ok, actor} <- actor(opts),
         surface when surface in [:ui, :api, :mcp] <- Keyword.get(opts, :surface, :ui) do
      command_identity = %{
        "action" => Atom.to_string(action),
        "bank_transaction_id" => transaction.id,
        "predecessor_attempt_id" => accepted_repost_predecessor_id(transaction, action),
        "request" => plan.request_identity,
        "surface" => Atom.to_string(surface),
        "target_locator" => plan.target_locator
      }

      key =
        Keyword.get(
          opts,
          :idempotency_key,
          Digest.component("bank-command-identity", command_identity)
        )

      ResourcePropagation.actor_context(
        plan.reference,
        actor,
        surface,
        plan.context_action,
        key,
        executor_id:
          Keyword.get(opts, :executor_id, "Backfill.Finance.BankTransactionMutationService"),
        idempotency_scope:
          Keyword.get(opts, :idempotency_scope, "bank-transaction:#{surface}:#{action}"),
        correlation_id:
          Keyword.get(
            opts,
            :correlation_id,
            Digest.component("bank-command-correlation", command_identity)
          )
      )
    else
      {:error, _reason} = error -> error
      _invalid -> {:error, :bank_transaction_command_surface_invalid}
    end
  end

  defp batch_context([_ | _] = plans, transactions, action, tenant, opts) do
    with {:ok, actor} <- actor(opts),
         surface when surface in [:ui, :api, :mcp] <- Keyword.get(opts, :surface, :ui),
         key when is_binary(key) <- Keyword.get(opts, :idempotency_key) do
      scope = Keyword.get(opts, :idempotency_scope, "bank-transaction:#{surface}:#{action}:batch")
      {stored_scope, key_hash} = Digest.idempotency(scope, key)
      accepted_group = mutation_group(tenant.id, stored_scope, key_hash)

      order =
        transactions
        |> Enum.zip(plans)
        |> Enum.with_index()
        |> Enum.map(fn {{transaction, plan_entry}, position} ->
          plan = elem(plan_entry, 1)

          batch_item_identity(
            transaction,
            plan,
            position,
            action,
            accepted_group,
            tenant.id
          )
        end)

      batch_authority = %{
        "action" => Atom.to_string(action),
        "items" => order,
        "size" => length(order)
      }

      group_identity = %{
        "action" => Atom.to_string(action),
        "items" =>
          Enum.map(order, fn item ->
            Map.take(item, [
              "bank_transaction_id",
              "position",
              "request",
              "target_locator",
              "target_resource"
            ])
          end),
        "size" => length(order)
      }

      first_plan = plans |> hd() |> elem(1)

      with {:ok, context} <-
             ResourcePropagation.actor_context(
               first_plan.reference,
               actor,
               surface,
               first_plan.context_action,
               key,
               executor_id:
                 Keyword.get(
                   opts,
                   :executor_id,
                   "Backfill.Finance.BankTransactionMutationService/batch"
                 ),
               idempotency_scope: scope,
               correlation_id:
                 Digest.component("bank-batch-order", %{
                   "batch" => group_identity,
                   "caller_correlation_id" => Keyword.get(opts, :correlation_id)
                 })
             ) do
        {:ok, {context, batch_authority}}
      end
    else
      {:error, _reason} = error -> error
      nil -> {:error, :bank_transaction_batch_idempotency_key_required}
      _invalid -> {:error, :bank_transaction_command_surface_invalid}
    end
  end

  defp batch_item_identity(transaction, plan, position, action, accepted_group, tenant_id) do
    accepted =
      if accepted_group do
        item_key = "#{position}:#{transaction.id}"

        Repo.with_tenant(tenant_id, fn ->
          BankTransactionMutationAttempt
          |> where(
            [attempt],
            attempt.tenant_id == ^tenant_id and
              attempt.mutation_group_id == ^accepted_group.id and
              attempt.item_key == ^item_key and
              attempt.action == ^action
          )
          |> Repo.one()
        end)
      end

    if accepted do
      state = accepted.authority["state"]

      %{
        "account_reads" => state["account_reads"],
        "bank_head" => state["bank_head"],
        "bank_transaction_id" => transaction.id,
        "categorization" => state["categorization"],
        "position" => position,
        "request" => get_in(state, ["item", "selection"]),
        "target_locator" => state["target_locator"],
        "target_resource" => get_in(state, ["target", "resource"])
      }
    else
      %{
        "account_reads" => plan.account_reads,
        "bank_head" => BankTransactionMutationCompanion.bank_head(transaction),
        "bank_transaction_id" => transaction.id,
        "categorization" => plan.categorization,
        "position" => position,
        "request" => plan.request_identity,
        "target_locator" => plan.target_locator,
        "target_resource" => Atom.to_string(plan.reference)
      }
    end
  end

  defp item_authority(transaction, plan, opts) do
    %{
      "batch" => Keyword.get(opts, :batch_authority),
      "batch_size" => Keyword.get(opts, :batch_size, 1),
      "bank_transaction_id" => transaction.id,
      "item_key" => Keyword.get(opts, :item_key, "0:#{transaction.id}"),
      "position" => Keyword.get(opts, :item_position, 0),
      "selection" => plan.request_identity,
      "selection_digest" =>
        Digest.component("bank-item-selection", %{
          "categorization" => plan.categorization,
          "request" => plan.request_identity
        })
    }
  end

  defp accepted_retry(context, item, transaction, action) do
    attempt =
      Repo.with_tenant(context.tenant_id, fn ->
        BankTransactionMutationAttempt
        |> where(
          [attempt],
          attempt.tenant_id == ^context.tenant_id and
            attempt.mutation_group_id == ^context.id and attempt.item_key == ^item["item_key"]
        )
        |> Repo.one()
      end)

    case attempt do
      nil ->
        {:ok, nil}

      %{action: ^action} = attempt ->
        state = attempt.authority["state"]
        caller_head = BankTransactionMutationCompanion.bank_head(transaction)

        with true <- BankTransactionMutationAttempt.valid_authority?(attempt),
             true <- state["item"] == item,
             true <- state["group"] == BankTransactionMutationCompanion.group_authority(context),
             true <- caller_head in [state["bank_head"], attempt.result_bank_head],
             {:ok, current} <- current_bank_transaction(attempt),
             true <-
               attempt.result_bank_head == BankTransactionMutationCompanion.bank_head(current),
             true <- accepted_account_dependencies?(attempt, current),
             true <- active_attempt_edge?(attempt, action),
             true <- active_application_projection?(attempt, action),
             true <- active_attempt_target?(attempt) do
          accepted_result(attempt, current)
        else
          false -> {:error, :bank_transaction_retry_authority_mismatch}
        end

      _changed_action ->
        {:error, :bank_transaction_retry_action_mismatch}
    end
  end

  defp accepted_unpost_retry(transaction, tenant, opts) do
    with {:ok, actor} <- actor(opts),
         surface when surface in [:ui, :api, :mcp] <- Keyword.get(opts, :surface, :ui),
         key when is_binary(key) <- Keyword.get(opts, :idempotency_key),
         scope = Keyword.get(opts, :idempotency_scope, "bank-transaction:#{surface}:unpost"),
         {stored_scope, key_hash} <- Digest.idempotency(scope, key),
         %LedgerMutationGroup{} = group <- mutation_group(tenant.id, stored_scope, key_hash),
         %BankTransactionMutationAttempt{} = attempt <-
           group_attempt(tenant.id, group.id, transaction.id, :unpost),
         {:ok, reference} <- retry_reference(attempt.target_document_type),
         {:ok, context} <-
           ResourcePropagation.actor_context(
             reference,
             actor,
             surface,
             :void,
             key,
             executor_id:
               Keyword.get(opts, :executor_id, "Backfill.Finance.BankTransactionMutationService"),
             idempotency_scope: scope,
             correlation_id: Keyword.get(opts, :correlation_id, group.correlation_id)
           ),
         true <- BankTransactionMutationAttempt.valid_authority?(attempt),
         true <-
           attempt.authority["state"]["group"] ==
             BankTransactionMutationCompanion.group_authority(context),
         true <-
           attempt.result_bank_head == BankTransactionMutationCompanion.bank_head(transaction),
         true <- accepted_account_dependencies?(attempt, transaction),
         true <- active_attempt_edge?(attempt, :unpost),
         true <- active_application_projection?(attempt, :unpost),
         true <- active_attempt_target?(attempt) do
      accepted_result(attempt, transaction)
    else
      nil -> {:ok, nil}
      false -> {:error, :bank_transaction_retry_authority_mismatch}
      {:error, _reason} = error -> error
      _invalid -> {:error, :bank_transaction_command_surface_invalid}
    end
  end

  defp mutation_group(tenant_id, scope, key_hash) do
    Repo.with_tenant(tenant_id, fn ->
      LedgerMutationGroup
      |> where(
        [group],
        group.tenant_id == ^tenant_id and group.idempotency_scope == ^scope and
          group.idempotency_key_hash == ^key_hash
      )
      |> Repo.one()
    end)
  end

  defp group_attempt(tenant_id, group_id, transaction_id, action) do
    Repo.with_tenant(tenant_id, fn ->
      BankTransactionMutationAttempt
      |> where(
        [attempt],
        attempt.tenant_id == ^tenant_id and attempt.mutation_group_id == ^group_id and
          attempt.bank_transaction_id == ^transaction_id and attempt.action == ^action
      )
      |> Repo.one()
    end)
  end

  defp accepted_batch_attempt(tenant_id, transaction, position, action, opts) do
    surface = Keyword.get(opts, :surface, :ui)
    key = Keyword.get(opts, :idempotency_key)

    if surface in [:ui, :api, :mcp] and is_binary(key) do
      scope =
        Keyword.get(opts, :idempotency_scope, "bank-transaction:#{surface}:#{action}:batch")

      {stored_scope, key_hash} = Digest.idempotency(scope, key)

      case mutation_group(tenant_id, stored_scope, key_hash) do
        nil ->
          {:ok, nil}

        group ->
          attempt =
            Repo.with_tenant(tenant_id, fn ->
              BankTransactionMutationAttempt
              |> where(
                [attempt],
                attempt.tenant_id == ^tenant_id and
                  attempt.mutation_group_id == ^group.id and
                  attempt.bank_transaction_id == ^transaction.id and attempt.action == ^action
              )
              |> Repo.one()
            end)

          expected_item_key = "#{position}:#{transaction.id}"

          case attempt do
            nil ->
              {:ok, nil}

            %{item_key: ^expected_item_key} = attempt ->
              {:ok, attempt}

            _changed_position ->
              {:error, :bank_transaction_batch_order_mismatch}
          end
      end
    else
      {:ok, nil}
    end
  end

  defp retry_plan_from_attempt(attempt) do
    state = attempt.authority["state"]
    {:ok, reference} = retry_reference(attempt.target_document_type)

    %{
      account_reads: state["account_reads"],
      categorization: state["categorization"],
      context_action: :void,
      reference: reference,
      request_identity: get_in(state, ["item", "selection"]),
      target_locator: state["target_locator"]
    }
  end

  defp retry_reference("finance.payment"), do: {:ok, :payment}
  defp retry_reference("finance.bill_payment"), do: {:ok, :bill_payment}
  defp retry_reference("finance.expense"), do: {:ok, :expense}
  defp retry_reference("finance.deposit"), do: {:ok, :deposit}
  defp retry_reference("finance.bank_transfer"), do: {:ok, :bank_transfer}
  defp retry_reference(_document_type), do: {:error, :bank_unpost_target_not_registered}

  defp active_attempt_edge?(attempt, action) do
    expected_status = if(action == :post, do: "active", else: "withdrawn")
    state = attempt.authority["state"]
    identity = state["edge_identity"]

    Repo.with_tenant(attempt.tenant_id, fn ->
      DocumentEdge
      |> where(
        [edge],
        edge.tenant_id == ^attempt.tenant_id and edge.id == ^attempt.document_edge_id
      )
      |> Repo.one()
      |> case do
        nil ->
          false

        edge ->
          metadata = edge.metadata || %{}

          base_matches =
            edge.source_document_type == "bank_transaction" and
              edge.source_document_id == attempt.bank_transaction_id and
              edge.target_document_type == identity["target_document_type"] and
              edge.target_document_id == attempt.target_document_id and
              Atom.to_string(edge.edge_type) == identity["edge_type"] and
              edge.source_system == "bank_transaction_mutation" and
              Map.get(metadata, "application_status") == expected_status

          case action do
            :post ->
              base_matches and edge.source_ref == attempt.id and
                Map.get(metadata, "attempt_id") == attempt.id and
                Map.get(metadata, "authority_digest") == attempt.authority_digest and
                Map.get(metadata, "root_mutation_id") == attempt.root_mutation_id and
                Map.get(metadata, "target_version_id") == attempt.target_version_id

            :unpost ->
              prior = state["reverses_attempt"] || %{}

              base_matches and edge.source_ref == prior["id"] and
                Map.get(metadata, "attempt_id") == prior["id"] and
                Map.get(metadata, "authority_digest") == prior["authority_digest"] and
                Map.get(metadata, "root_mutation_id") == prior["root_mutation_id"] and
                Map.get(metadata, "target_version_id") == prior["target_version_id"] and
                Map.get(metadata, "withdrawal_attempt_id") == attempt.id and
                Map.get(metadata, "withdrawal_mutation_id") == attempt.root_mutation_id
          end
      end
    end)
  end

  defp active_attempt_target?(attempt) do
    Repo.with_tenant(attempt.tenant_id, fn ->
      case StoredIntegrity.current_head(
             attempt.tenant_id,
             attempt.target_document_id,
             [attempt.target_document_type]
           ) do
        {:ok, %{version: version}} ->
          version.id == attempt.target_version_id and
            StoredIntegrity.content_hash(version) == attempt.target_content_hash

        {:error, _reason} ->
          false
      end
    end)
  end

  defp active_application_projection?(
         %{target_document_type: type} = attempt,
         action
       )
       when type in ["finance.payment", "finance.bill_payment"] do
    state = attempt.authority["state"]
    authority = state["application_authority"]
    evidence = state["application_evidence"]

    with true <-
           BankTransactionMutationAttempt.valid_application_authority?(
             attempt,
             authority,
             evidence,
             action
           ),
         allocations when is_list(allocations) <- get_in(evidence, ["state", "allocations"]) do
      Repo.with_tenant(attempt.tenant_id, fn ->
        Enum.all?(allocations, &active_application_edge?(attempt, evidence, action, &1))
      end)
    else
      _invalid -> false
    end
  end

  defp active_application_projection?(_attempt, _action), do: true

  defp active_application_edge?(attempt, evidence, action, allocation) do
    {source_type, target_type, target_id, mutation_key, child_mutation_key, child_version_key} =
      case attempt.target_document_type do
        "finance.payment" ->
          {"payment", "invoice", allocation["invoice_id"], "payment_mutation_id",
           "invoice_mutation_id", "invoice_version_id"}

        "finance.bill_payment" ->
          {"bill_payment", "vendor_bill", allocation["bill_id"], "bill_payment_mutation_id",
           "vendor_bill_mutation_id", "vendor_bill_version_id"}
      end

    expected_status = if(action == :post, do: "active", else: "withdrawn")
    allocation_id = allocation["allocation_id"]

    DocumentEdge
    |> where(
      [edge],
      edge.tenant_id == ^attempt.tenant_id and
        edge.source_document_type == ^source_type and
        edge.source_document_id == ^attempt.target_document_id and
        edge.target_document_type == ^target_type and edge.target_document_id == ^target_id and
        edge.edge_type == :settles and edge.source_ref == ^allocation_id
    )
    |> Repo.one()
    |> case do
      nil ->
        false

      edge ->
        metadata = edge.metadata || %{}

        base =
          metadata["application_status"] == expected_status and
            metadata["application_evidence_digest"] == evidence["digest"] and
            metadata[mutation_key] == attempt.root_mutation_id and
            same_decimal?(
              metadata["amount"] || metadata["withdrawn_amount"],
              allocation["amount"]
            )

        if action == :post do
          base and is_binary(metadata[child_mutation_key]) and
            is_binary(metadata[child_version_key])
        else
          base and metadata["withdrawal_mutation_id"] == attempt.root_mutation_id
        end
    end
  end

  defp same_decimal?(left, right) do
    case {Decimal.cast(left), Decimal.cast(right)} do
      {{:ok, left}, {:ok, right}} -> Decimal.compare(left, right) == :eq
      _invalid -> false
    end
  end

  defp accepted_result(attempt, transaction) do
    with {:ok, resource} <- retry_resource(attempt.target_document_type),
         {:ok, linked_document} <-
           Ash.get(resource, attempt.target_document_id,
             tenant: attempt.tenant_id,
             authorize?: false
           ) do
      {:ok,
       %{
         bank_transaction: transaction,
         document_id: attempt.target_document_id,
         document_type: attempt.target_document_type,
         linked_document: linked_document,
         mutation_group_id: attempt.mutation_group_id,
         mutation_id: attempt.root_mutation_id,
         version_id: attempt.target_version_id
       }}
    else
      {:error, _reason} -> {:error, :bank_transaction_retry_target_missing}
    end
  end

  defp retry_resource("finance.expense"), do: {:ok, Backfill.Resources.Finance.Expense}
  defp retry_resource("finance.payment"), do: {:ok, Backfill.Resources.Finance.Payment}

  defp retry_resource("finance.bill_payment"),
    do: {:ok, Backfill.Resources.Finance.BillPayment}

  defp retry_resource("finance.deposit"), do: {:ok, Backfill.Resources.Finance.Deposit}

  defp retry_resource("finance.bank_transfer"),
    do: {:ok, Backfill.Resources.Finance.BankTransfer}

  defp retry_resource(_document_type), do: {:error, :bank_unpost_target_not_registered}

  defp accepted_account_dependencies?(attempt, transaction) do
    state = attempt.authority["state"]
    expected_accounts = state["account_reads"]

    with {:ok, _bank_account, bank_account_read} <-
           bank_account(transaction, attempt.tenant_id),
         true <- bank_account_read == state["bank_account_read"],
         {:ok, account_reads} <-
           account_reads(
             attempt.tenant_id,
             Enum.map(expected_accounts, & &1["account_id"])
           ) do
      account_reads == expected_accounts
    else
      _changed_or_missing -> false
    end
  end

  defp current_bank_transaction(attempt) do
    case Banking.get_bank_transaction(attempt.bank_transaction_id,
           tenant: attempt.tenant_id,
           authorize?: false
         ) do
      {:ok, %BankTransaction{} = transaction} -> {:ok, transaction}
      {:error, _reason} -> {:error, :bank_transaction_retry_state_missing}
    end
  end

  defp validate_persisted_group(context) do
    Repo.with_tenant(context.tenant_id, fn ->
      LedgerMutationGroup
      |> where([group], group.tenant_id == ^context.tenant_id and group.id == ^context.id)
      |> Repo.one()
      |> case do
        nil -> :ok
        %{correlation_id: correlation_id} when correlation_id == context.correlation_id -> :ok
        _group -> {:error, :bank_transaction_batch_order_mismatch}
      end
    end)
  end

  defp active_post_attempt(tenant_id, %BankTransaction{} = transaction) do
    attempt_id = get_in(transaction.metadata || %{}, ["bank_mutation_attempt_id"])

    if is_binary(attempt_id) do
      Repo.with_tenant(tenant_id, fn ->
        reversed =
          from(reversal in BankTransactionMutationAttempt,
            where:
              reversal.tenant_id == ^tenant_id and reversal.action == :unpost and
                reversal.reverses_attempt_id == ^attempt_id,
            select: 1
          )

        BankTransactionMutationAttempt
        |> where(
          [attempt],
          attempt.tenant_id == ^tenant_id and attempt.id == ^attempt_id and
            attempt.bank_transaction_id == ^transaction.id and attempt.action == :post and
            not exists(subquery(reversed))
        )
        |> Repo.one()
        |> case do
          nil -> {:error, :bank_posting_attempt_missing}
          attempt -> {:ok, attempt}
        end
      end)
    else
      {:error, :bank_posting_attempt_missing}
    end
  end

  defp posting_predecessor(_transaction, :unpost, _tenant_id), do: {:ok, nil}

  defp posting_predecessor(%BankTransaction{} = transaction, :post, tenant_id) do
    case get_in(transaction.metadata || %{}, ["bank_unpost_attempt_id"]) do
      nil ->
        {:ok, nil}

      predecessor_id when is_binary(predecessor_id) ->
        predecessor =
          Repo.with_tenant(tenant_id, fn ->
            BankTransactionMutationAttempt
            |> where(
              [attempt],
              attempt.tenant_id == ^tenant_id and attempt.id == ^predecessor_id and
                attempt.bank_transaction_id == ^transaction.id and attempt.action == :unpost
            )
            |> Repo.one()
          end)

        with %BankTransactionMutationAttempt{} = predecessor <- predecessor,
             true <- BankTransactionMutationAttempt.valid_authority?(predecessor),
             true <-
               predecessor.result_bank_head ==
                 BankTransactionMutationCompanion.bank_head(transaction),
             true <- active_attempt_edge?(predecessor, :unpost),
             true <- active_attempt_target?(predecessor) do
          {:ok, predecessor}
        else
          _invalid -> {:error, :bank_transaction_repost_predecessor_invalid}
        end

      _invalid ->
        {:error, :bank_transaction_repost_predecessor_invalid}
    end
  end

  defp accepted_repost_predecessor_id(transaction, :post),
    do: get_in(transaction.metadata || %{}, ["bank_unpost_attempt_id"])

  defp accepted_repost_predecessor_id(_transaction, _action), do: nil

  defp application_companion(%{application_action: nil}, _context, _opts), do: nil

  defp application_companion(%{spec: Payment} = plan, context, opts) do
    PaymentApplication.new(
      context,
      plan.application_action,
      plan.command_action,
      plan.payload,
      payment_application_fault: Keyword.get(opts, :application_fault_stage)
    )
  end

  defp application_companion(%{spec: BillPayment} = plan, context, opts) do
    BillPaymentApplication.new(
      context,
      plan.application_action,
      plan.command_action,
      plan.payload,
      bill_payment_application_fault: Keyword.get(opts, :application_fault_stage)
    )
  end

  defp build_batch_plans(transactions, tenant, opts) do
    transactions
    |> Enum.reduce_while({:ok, []}, fn transaction, {:ok, plans} ->
      categorization = categorization_from_transaction(transaction)

      case posting_plan(transaction, categorization, :standard, tenant, opts) do
        {:ok, plan} ->
          plan = Map.put(plan, :request_identity, selection_identity(:standard))
          {:cont, {:ok, [{transaction, plan} | plans]}}

        {:error, reason} ->
          {:halt, {:error, {transaction.id, reason}}}
      end
    end)
    |> case do
      {:ok, plans} -> {:ok, Enum.reverse(plans)}
      {:error, _reason} = error -> error
    end
  end

  defp build_reversal_batch_plans(transactions, tenant, opts) do
    transactions
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {transaction, position}, {:ok, plans} ->
      case accepted_batch_attempt(tenant.id, transaction, position, :unpost, opts) do
        {:ok, %BankTransactionMutationAttempt{} = accepted} ->
          plan = retry_plan_from_attempt(accepted)
          {:cont, {:ok, [{transaction, plan, nil, accepted} | plans]}}

        {:ok, nil} ->
          with {:ok, prior} <- active_post_attempt(tenant.id, transaction),
               {:ok, plan} <- reversal_plan(transaction, prior, tenant, opts) do
            plan = Map.put(plan, :request_identity, reversal_identity(prior))
            {:cont, {:ok, [{transaction, plan, prior, nil} | plans]}}
          else
            {:error, reason} -> {:halt, {:error, {transaction.id, reason}}}
          end

        {:error, :bank_transaction_batch_order_mismatch} ->
          {:halt, {:error, :bank_transaction_batch_order_mismatch}}

        {:error, reason} ->
          {:halt, {:error, {transaction.id, reason}}}
      end
    end)
    |> case do
      {:ok, plans} -> {:ok, Enum.reverse(plans)}
      {:error, _reason} = error -> error
    end
  end

  defp validate_batch([]), do: {:error, :bank_transaction_batch_empty}

  defp validate_batch(transactions) do
    ids = Enum.map(transactions, & &1.id)

    if Enum.uniq(ids) == ids,
      do: :ok,
      else: {:error, :bank_transaction_batch_item_duplicate}
  end

  defp batch_idempotency_key(transactions, action) do
    items =
      Enum.map(transactions, fn transaction ->
        cycle_attempt_id =
          case action do
            :post -> get_in(transaction.metadata || %{}, ["bank_unpost_attempt_id"])
            :unpost -> get_in(transaction.metadata || %{}, ["bank_mutation_attempt_id"])
          end

        %{
          "bank_transaction_id" => transaction.id,
          "cycle_attempt_id" => cycle_attempt_id
        }
      end)

    Digest.component("bank-transaction-batch-command", %{
      "action" => Atom.to_string(action),
      "items" => items
    })
  end

  defp cycle_idempotency_key(transaction, :unpost) do
    Digest.component("bank-transaction-unpost-command", %{
      "bank_transaction_id" => transaction.id,
      "posting_attempt_id" => get_in(transaction.metadata || %{}, ["bank_mutation_attempt_id"])
    })
  end

  defp bank_account(transaction, tenant_id) do
    case Ash.get(BankAccount, transaction.bank_account_id,
           tenant: tenant_id,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %BankAccount{tenant_id: ^tenant_id} = account}
      when not is_nil(account.gl_account_id) ->
        cond do
          account.status != :active ->
            {:error, :bank_transaction_bank_account_inactive}

          normalize_currency(account.currency) != normalize_currency(transaction.currency) ->
            {:error, :bank_transaction_bank_account_currency_mismatch}

          true ->
            {:ok, account, BankTransactionMutationCompanion.bank_account_read(account)}
        end

      {:ok, _account} ->
        {:error, :bank_account_gl_account_id_required}

      {:error, reason} ->
        {:error, {:bank_account_dependency_failed, reason}}
    end
  end

  defp account_reads(tenant_id, ids) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    accounts =
      Account
      |> Ash.Query.filter(tenant_id == ^tenant_id and id in ^ids)
      |> Ash.read!(tenant: tenant_id, authorize?: false)

    cond do
      length(accounts) != length(ids) ->
        {:error, :bank_transaction_account_dependency_missing}

      Enum.any?(accounts, &(&1.active != true)) ->
        {:error, :bank_transaction_account_dependency_inactive}

      true ->
        {:ok,
         accounts
         |> Enum.sort_by(& &1.id)
         |> Enum.map(&BankTransactionMutationCompanion.account_read/1)}
    end
  end

  defp resolve_invoice_allocations(allocations, tenant_id, payment_source_id) do
    keys = Map.keys(allocations)

    invoices =
      Invoice
      |> Ash.Query.filter(tenant_id == ^tenant_id and id in ^keys)
      |> Ash.read!(tenant: tenant_id, authorize?: false)

    rows =
      allocations
      |> Enum.reduce_while({:ok, []}, fn {key, amount}, {:ok, rows} ->
        invoice = Enum.find(invoices, &(&1.id == key))

        with %Invoice{} <- invoice,
             {:ok, amount} <- positive_amount(amount) do
          row = %{
            "allocation_id" =>
              Digest.component(
                "bank-invoice-allocation",
                [tenant_id, payment_source_id, invoice.id]
              ),
            "invoice_id" => invoice.id,
            "amount" => decimal(amount),
            "final_allocation" => false
          }

          {:cont, {:ok, [{invoice, row} | rows]}}
        else
          nil -> {:halt, {:error, :bank_transaction_selected_invoice_missing}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case rows do
      {:ok, rows} ->
        rows = Enum.sort_by(rows, fn {invoice, _row} -> invoice.id end)
        {:ok, Enum.map(rows, &elem(&1, 0)), Enum.map(rows, &elem(&1, 1))}

      {:error, _reason} = error ->
        error
    end
  end

  defp selected_heads(tenant_id, documents, document_types) do
    documents
    |> Enum.sort_by(& &1.id)
    |> Enum.reduce_while({:ok, []}, fn document, {:ok, heads} ->
      case StoredIntegrity.current_head(tenant_id, document.id, document_types) do
        {:ok, %{version: head}} ->
          {:cont, {:ok, [BankTransactionMutationCompanion.resource_head(head) | heads]}}

        {:error, _reason} ->
          {:halt, {:error, :bank_transaction_selected_head_invalid}}
      end
    end)
    |> case do
      {:ok, heads} -> {:ok, Enum.reverse(heads)}
      {:error, _reason} = error -> error
    end
  end

  defp one_customer([%{customer_id: customer_id} | rest]) when not is_nil(customer_id) do
    if Enum.all?(rest, &(&1.customer_id == customer_id)),
      do: {:ok, customer_id},
      else: {:error, :bank_transaction_invoice_customer_mismatch}
  end

  defp one_customer(_invoices), do: {:error, :bank_transaction_invoice_customer_required}

  defp target_binding(_spec, _tenant_id, nil), do: {:ok, nil, :create, nil}

  defp target_binding(spec, tenant_id, document) do
    case ResourcePropagation.current_version(spec, tenant_id, document.id) do
      {:ok, head} ->
        {:ok, document.id, :update, BankTransactionMutationCompanion.resource_head(head)}

      {:error, _reason} = error ->
        error
    end
  end

  defp validate_selected_target(_located, nil), do: :ok
  defp validate_selected_target(%{id: id}, id), do: :ok

  defp validate_selected_target(_located, _selected),
    do: {:error, :bank_transaction_selected_target_mismatch}

  defp put_workflow_identity(payload, :deposit),
    do: Map.put(payload, "deposit_id", payload["source_id"])

  defp put_workflow_identity(payload, :bank_transfer),
    do: Map.put(payload, "transfer_id", payload["source_id"])

  defp put_workflow_identity(payload, _reference), do: payload

  defp tenant_resource(resource, id, tenant_id) do
    case Ash.get(resource, id, tenant: tenant_id, authorize?: false, not_found_error?: false) do
      {:ok, nil} -> {:error, :bank_transaction_selected_target_missing}
      {:ok, %{tenant_id: ^tenant_id} = document} -> {:ok, document}
      {:ok, _document} -> {:error, :tenant_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_expense_unmatched(tenant_id, expense, payload) do
    active_match? =
      Repo.with_tenant(tenant_id, fn ->
        DocumentEdge
        |> where(
          [edge],
          edge.tenant_id == ^tenant_id and edge.target_document_type == "expense" and
            edge.target_document_id == ^expense.id and edge.edge_type == :matches and
            edge.source_system == "bank_transaction_mutation" and
            fragment("?->>'application_status' = 'active'", edge.metadata)
        )
        |> Repo.exists?()
      end)

    if is_nil(expense.bank_transaction_id) and
         is_nil(get_in(payload, ["metadata", "bank_transaction_match"])) and not active_match?,
       do: :ok,
       else: {:error, :bank_transaction_selected_expense_already_matched}
  end

  defp validate_selected_party(nil, _selected, _kind), do: :ok
  defp validate_selected_party(selected, selected, _kind), do: :ok

  defp validate_selected_party(_caller, _selected, :customer),
    do: {:error, :bank_transaction_invoice_customer_mismatch}

  defp validate_selected_party(_caller, _selected, :vendor),
    do: {:error, :bank_transaction_vendor_mismatch}

  defp require_exact_account(account_id, account_id) when is_binary(account_id), do: :ok

  defp require_exact_account(_resource_account_id, _bank_account_id),
    do: {:error, :bank_transaction_payment_account_mismatch}

  defp validate_prior_attempt(prior, transaction) do
    cond do
      not BankTransactionMutationAttempt.valid_authority?(prior) ->
        {:error, :bank_unpost_prior_attempt_tampered}

      prior.action != :post ->
        {:error, :bank_unpost_prior_attempt_invalid}

      prior.bank_transaction_id != transaction.id ->
        {:error, :bank_unpost_prior_attempt_mismatch}

      prior.target_version_id != transaction.canonical_document_version_id ->
        {:error, :bank_unpost_version_link_mismatch}

      prior.result_bank_head != BankTransactionMutationCompanion.bank_head(transaction) ->
        case BankTransactionSuccessorService.current_posting_successor(transaction, prior) do
          {:ok, _successor} -> :ok
          {:error, _reason} -> {:error, :bank_unpost_bank_head_changed}
        end

      true ->
        :ok
    end
  end

  defp successor_authority(prior, transaction) do
    if prior.result_bank_head == BankTransactionMutationCompanion.bank_head(transaction) do
      {:ok, nil}
    else
      case BankTransactionSuccessorService.current_posting_successor(transaction, prior) do
        {:ok, successor} ->
          {:ok,
           %{
             "accepted_at" => DateTime.to_iso8601(successor.accepted_at),
             "action" => Atom.to_string(successor.action),
             "authority_digest" => successor.authority_digest,
             "id" => successor.id,
             "linked_target" => successor.linked_target,
             "mutation_group_id" => successor.mutation_group_id,
             "posting_attempt_id" => successor.posting_attempt_id,
             "predecessor_attempt_id" => successor.predecessor_attempt_id,
             "prior_bank_head" => successor.prior_bank_head,
             "result_bank_head" => successor.result_bank_head
           }}

        {:error, _reason} ->
          {:error, :bank_unpost_successor_authority_invalid}
      end
    end
  end

  defp reversal_account_reads(tenant_id, bank_account, prior, _head) do
    state = prior.authority["state"]
    expected_accounts = state["account_reads"]

    with true <-
           BankTransactionMutationCompanion.bank_account_read(bank_account) ==
             state["bank_account_read"],
         {:ok, account_reads} <-
           account_reads(
             tenant_id,
             Enum.map(expected_accounts, & &1["account_id"]) ++ [bank_account.gl_account_id]
           ),
         true <- account_reads == expected_accounts do
      {:ok, account_reads}
    else
      false -> {:error, :bank_unpost_account_dependency_changed}
      {:error, _reason} -> {:error, :bank_unpost_account_dependency_changed}
    end
  end

  defp distinct_transfer_accounts(bank_account_id, categorization) do
    transfer_account_id = categorization["transfer_account_id"]

    cond do
      is_nil(transfer_account_id) -> {:error, :transfer_account_id_required}
      bank_account_id == transfer_account_id -> {:error, :bank_transfer_accounts_must_differ}
      true -> :ok
    end
  end

  defp validate_transfer_direction(transaction, "transfer_in", _bank_account),
    do: require_transaction_direction(transaction, :inflow)

  defp validate_transfer_direction(transaction, "transfer_out", _bank_account),
    do: require_transaction_direction(transaction, :outflow)

  defp validate_transfer_direction(transaction, "credit_card_payment", %{
         account_type: "credit_card"
       }),
       do: require_transaction_direction(transaction, :inflow)

  defp validate_transfer_direction(transaction, "credit_card_payment", _bank_account),
    do: require_transaction_direction(transaction, :outflow)

  defp validate_transfer_direction(_transaction, _type, _bank_account),
    do: {:error, :bank_transfer_direction_invalid}

  defp validate_expense_direction(transaction, type)
       when type in ["refund", "credit_card_credit"],
       do: require_transaction_direction(transaction, :inflow)

  defp validate_expense_direction(transaction, type) when type in @expense_types,
    do: require_transaction_direction(transaction, :outflow)

  defp validate_expense_direction(_transaction, _type),
    do: {:error, :bank_transaction_expense_direction_invalid}

  defp validate_tenant(%{tenant_id: tenant_id}, %{id: tenant_id}), do: :ok
  defp validate_tenant(_transaction, _tenant), do: {:error, :tenant_mismatch}

  defp ensure_module(module, reason) do
    if Code.ensure_loaded?(module), do: :ok, else: {:error, reason}
  end

  defp actor(opts) do
    case Keyword.get(opts, :actor) do
      %Actor{} = actor -> {:ok, actor}
      _actor -> {:error, :bank_transaction_actor_required}
    end
  end

  defp normalize_categorization(params) do
    Map.new(@categorization_fields, fn field ->
      value = Map.get(params, field, Map.get(params, String.to_existing_atom(field)))
      {field, if(value == "", do: nil, else: value)}
    end)
  end

  defp selection_identity(:standard), do: %{"kind" => "standard"}

  defp selection_identity({:invoices, allocations}) do
    %{
      "allocations" =>
        allocations
        |> Enum.map(fn {identity, amount} ->
          %{"identity" => to_string(identity), "amount" => decimal(amount)}
        end)
        |> Enum.sort_by(& &1["identity"]),
      "kind" => "invoice_application"
    }
  end

  defp selection_identity({:vendor_bill, vendor_bill_id, amount}) do
    %{
      "amount" => decimal(amount),
      "kind" => "vendor_bill_application",
      "vendor_bill_id" => vendor_bill_id
    }
  end

  defp selection_identity({:expense, expense_id}) do
    %{"expense_id" => expense_id, "kind" => "expense_application"}
  end

  defp posting_source_id(transaction, target) do
    base = "bank-transaction:#{transaction.id}:#{target}"

    case get_in(transaction.metadata || %{}, ["bank_unpost_attempt_id"]) do
      predecessor_id when is_binary(predecessor_id) -> "#{base}:after:#{predecessor_id}"
      _no_predecessor -> base
    end
  end

  defp reversal_identity(prior) do
    %{
      "kind" => "persisted_posting_reversal",
      "posting_attempt_digest" => prior.authority_digest,
      "posting_attempt_id" => prior.id
    }
  end

  defp categorization_from_transaction(transaction) do
    normalize_categorization(%{
      "category" => transaction.category,
      "transaction_type" => transaction.transaction_type,
      "expense_account_id" => transaction.expense_account_id,
      "revenue_account_id" => transaction.revenue_account_id,
      "transfer_account_id" => transaction.transfer_account_id,
      "customer_id" => transaction.customer_id,
      "vendor_id" => transaction.vendor_id
    })
  end

  defp positive_amount(amount) do
    case Decimal.cast(amount) do
      {:ok, amount} ->
        if Decimal.positive?(amount),
          do: {:ok, amount},
          else: {:error, :bank_transaction_application_amount_invalid}

      :error ->
        {:error, :bank_transaction_application_amount_invalid}
    end
  end

  defp require_full_allocation(rows, transaction_amount) do
    allocated =
      Enum.reduce(rows, Decimal.new(0), fn row, total ->
        Decimal.add(total, Decimal.new(row["amount"]))
      end)

    require_full_application_amount(allocated, transaction_amount)
  end

  defp require_full_application_amount(amount, transaction_amount) do
    if Decimal.compare(amount, Decimal.abs(transaction_amount)) == :eq,
      do: :ok,
      else: {:error, :bank_transaction_application_amount_mismatch}
  end

  defp require_transaction_direction(transaction, :inflow) do
    if Decimal.positive?(transaction.amount),
      do: :ok,
      else: {:error, :bank_transaction_inflow_required}
  end

  defp require_transaction_direction(transaction, :outflow) do
    if Decimal.negative?(transaction.amount),
      do: :ok,
      else: {:error, :bank_transaction_outflow_required}
  end

  defp require_resource_currency(resources, currency) do
    expected = normalize_currency(currency)

    if is_binary(expected) and
         Enum.all?(resources, &(normalize_currency(Map.get(&1, :currency)) == expected)) do
      :ok
    else
      {:error, :bank_transaction_selected_target_currency_mismatch}
    end
  end

  defp require_exact_amount(resource_amount, transaction_amount) do
    if Decimal.compare(Decimal.abs(resource_amount), Decimal.abs(transaction_amount)) == :eq,
      do: :ok,
      else: {:error, :bank_transaction_selected_expense_amount_mismatch}
  end

  defp normalize_currency(currency) when is_binary(currency),
    do: currency |> String.trim() |> String.upcase()

  defp normalize_currency(_currency), do: nil

  defp decimal(amount) do
    amount
    |> Decimal.abs()
    |> Decimal.normalize()
    |> Decimal.to_string(:normal)
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
