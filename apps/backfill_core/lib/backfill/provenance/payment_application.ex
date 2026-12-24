# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.PaymentApplication do
  @moduledoc """
  Atomic settlement projection for authenticated Payment commands.

  The Payment mutation is always the root. This companion locks the Payment
  target and affected Invoice rows and heads before the root effect, then
  verifies the authenticated post-hook root payload against the locked set
  and settlement edges before final acceptance. It reconciles additions, changes, and
  withdrawals and appends deterministic Invoice balance children with authenticated
  parent/root mutation links in the same database transaction.

  `DocumentEdge` remains the current graph projection. Its metadata points back to
  the Payment root and reciprocal Invoice child occurrences, while immutable
  Payment/Invoice versions and mutations retain the complete A-B-A history.
  """

  import Ecto.Query

  alias Backfill.Canonical.Payment, as: CanonicalPayment
  alias Backfill.Domains.Document
  alias Backfill.Inbound.Finance.{InvoiceReactor, ReactorHelpers}
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Policies.PaymentPack

  alias Backfill.Provenance.{
    Digest,
    DocumentTypeTransition,
    MutationContext,
    ResourceAtomicCompanion,
    ResourcePropagation,
    ResourceWriter,
    SettlementValidation,
    StoredIntegrity
  }

  alias Backfill.Provenance.Adapters.Payment, as: PaymentAdapter
  alias Backfill.Provenance.Codecs.Payment, as: PaymentCodec
  alias Backfill.Provenance.Specs.Payment, as: PaymentSpec
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalVersion, DocumentEdge, Tenant}
  alias Backfill.Resources.Finance.{Invoice, Payment}

  @behaviour ResourceAtomicCompanion

  @schema_version 1
  @active_status "active"
  @withdrawn_status "withdrawn"
  @invoice_document_types ["finance.invoice", "invoice"]

  @enforce_keys [
    :tenant_id,
    :group_kind,
    :action,
    :root_action,
    :source_evidence
  ]
  defstruct @enforce_keys ++ [:fault_stage]

  @type t :: %__MODULE__{
          tenant_id: Ecto.UUID.t(),
          group_kind: atom(),
          action: atom(),
          root_action: :create | :update | :complete,
          source_evidence: map(),
          fault_stage: term()
        }

  @doc "Builds the server-owned application companion for one accepted Payment root."
  @spec new(MutationContext.t(), atom(), :create | :update | :complete, map(), keyword()) :: t()
  def new(
        %MutationContext{} = context,
        action,
        root_action,
        payload,
        opts \\ []
      )
      when is_atom(action) and root_action in [:create, :update, :complete] and is_map(payload) do
    %__MODULE__{
      tenant_id: context.tenant_id,
      group_kind: context.group_kind,
      action: action,
      root_action: root_action,
      source_evidence: evidence(context, action, root_action, payload),
      fault_stage: Keyword.get(opts, :payment_application_fault)
    }
  end

  @impl ResourceAtomicCompanion
  def source_evidence(%__MODULE__{source_evidence: source_evidence}), do: source_evidence

  @impl ResourceAtomicCompanion
  def group_kind(%__MODULE__{group_kind: group_kind}), do: group_kind

  @impl ResourceAtomicCompanion
  def prepare_atomic(
        %__MODULE__{} = companion,
        %MutationContext{} = context,
        %{
          input_payload: payload,
          opts: opts,
          spec: PaymentSpec,
          target_locator: locator
        }
      ) do
    with :ok <- validate_context(companion, context, payload, opts),
         settings <- lock_period_settings(context),
         :ok <- lock_payment_target(context.tenant_id, locator),
         {:ok, payment} <- payment_target(companion, context.tenant_id, locator),
         :ok <- lock_payment_head(context.tenant_id, payment),
         :ok <- check_posting_period(settings, payment),
         edges <- payment_edges(context.tenant_id, payment),
         refs <- PaymentAdapter.invoice_dependency_ids(context.tenant_id, payload),
         {:ok, invoices} <- lock_invoices(context.tenant_id, impacted_invoice_ids(edges, refs)) do
      {:ok,
       %{
         actor: Keyword.get(opts, :actor),
         context: context,
         edges: edges,
         invoices: invoices,
         settings: settings,
         payment: payment
       }}
    end
  end

  def prepare_atomic(_companion, _context, _claim),
    do: {:error, :payment_application_companion_invalid}

  @impl ResourceAtomicCompanion
  def complete_atomic(
        %__MODULE__{} = companion,
        %{context: context, payment: prepared_payment, actor: actor, settings: settings} = state,
        %{mutation: root_mutation} = effect
      ) do
    with :ok <- maybe_inject_fault(companion, :after_payment),
         {:ok, payload, application_evidence} <-
           effective_application(companion, root_mutation),
         {:ok, payment} <-
           effective_payment(effect, prepared_payment, context.tenant_id, root_mutation),
         :ok <- check_posting_period(settings, payment),
         :ok <- check_dimensions(context, payment, payload),
         {:ok, desired} <- desired_allocations(payload, companion.action),
         {:ok, payment_amount} <- payment_amount(payload),
         :ok <- validate_payment_capacity(desired, payment_amount),
         impacted_ids <- impacted_invoice_ids(state.edges, Map.keys(desired)),
         {:ok, invoices} <- locked_invoices(state.invoices, impacted_ids),
         existing <- lock_payment_edges(context.tenant_id, payment),
         :ok <- validate_locked_payment_edges(existing, desired, impacted_ids),
         :ok <- validate_invoice_customers(payload, desired, invoices),
         :ok <- check_bank_application(context, payment),
         :ok <- check_receipt(context, payment, payload),
         :ok <-
           SettlementValidation.allocation_units(
             :payment,
             context.tenant_id,
             payload,
             desired,
             invoices
           ),
         {:ok, heads} <- exact_invoice_heads(context.tenant_id, invoices),
         incoming <- lock_incoming_edges(context.tenant_id, impacted_ids),
         :ok <- validate_active_edge_amounts(incoming),
         {:ok, plans} <-
           build_plans(payment, existing, desired, invoices, heads, incoming),
         {:ok, notifications, children} <-
           reconcile_plans(
             plans,
             companion,
             application_evidence,
             context,
             actor,
             root_mutation
           ) do
      {:ok,
       effect
       |> Map.update(:notifications, notifications, &(&1 ++ notifications))
       |> Map.put(:application_children, Enum.reverse(children))}
    end
  end

  def complete_atomic(_companion, _state, _effect),
    do: {:error, :payment_application_companion_invalid}

  # New actor commands serialize with a close. Retries return the accepted
  # effect before this companion runs. Payment-link webhooks use the same
  # companion to record external events and retain their ingestion rules.
  defp lock_period_settings(%{group_kind: kind, tenant_id: tenant_id})
       when kind in [:api, :ui, :mcp] do
    Repo.one!(
      from(t in Tenant,
        where: t.id == ^tenant_id,
        select: struct(t, [:books_closed_through]),
        lock: "FOR SHARE"
      )
    )
  end

  defp lock_period_settings(_context), do: nil

  # Both the previous and effective completed payment can affect the ledger.
  # Match the canonical version's posting date, including on confirmation.
  defp check_posting_period(%Tenant{}, %Payment{status: :completed, occurred_at: nil}),
    do: {:error, :payment_occurred_at_missing}

  defp check_posting_period(%Tenant{} = settings, %Payment{status: :completed} = payment) do
    date = DateTime.to_date(payment.occurred_at)

    case PeriodLock.status(settings, date) do
      :open ->
        :ok

      {:locked, cutoff} ->
        {:error, {:period_closed, PeriodLock.period_closed_error(date, cutoff)}}

      {:error, _} = error ->
        error
    end
  end

  defp check_posting_period(_settings, _payment), do: :ok

  # Validate the effective post-hook payload inside the same transaction as the
  # receipt and allocations. Imports, pending payments and voids retain their own rules.
  defp check_dimensions(%{group_kind: kind, tenant_id: id}, %Payment{status: :completed}, payload)
       when kind in [:ui, :api, :mcp],
       do: PaymentPack.validate_dimensions(id, payload)

  defp check_dimensions(_context, _payment, _payload), do: :ok

  defp reconcile_plans(plans, companion, evidence, context, actor, root_mutation) do
    Enum.reduce_while(plans, {:ok, [], []}, fn plan, {:ok, notifications, children} ->
      case reconcile_invoice(companion, evidence, context, actor, root_mutation, plan) do
        {:ok, edge_notifications, child} ->
          {:cont, {:ok, notifications ++ edge_notifications, [child | children]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp effective_application(companion, root_mutation) do
    with %{"payload" => payload, "application_evidence" => stored_evidence}
         when is_map(payload) and is_map(stored_evidence) <- root_mutation.command,
         {:ok, expected_evidence} <-
           PaymentCodec.application_evidence(companion.source_evidence, payload),
         true <- stored_evidence == expected_evidence do
      {:ok, payload, stored_evidence}
    else
      false -> {:error, :payment_application_evidence_mismatch}
      {:error, _reason} = error -> error
      _invalid -> {:error, :payment_application_evidence_missing}
    end
  end

  defp effective_payment(
         %{document: %Payment{} = payment},
         prepared_payment,
         tenant_id,
         root_mutation
       ) do
    with true <- payment.tenant_id == tenant_id,
         true <- payment.id == root_mutation.document_id,
         true <- is_nil(prepared_payment) or prepared_payment.id == payment.id do
      {:ok, payment}
    else
      false -> {:error, :payment_application_target_mismatch}
    end
  end

  defp effective_payment(_effect, _prepared_payment, _tenant_id, _root_mutation),
    do: {:error, :payment_application_target_missing}

  defp validate_context(companion, context, payload, opts) do
    command_action = Keyword.get(opts, :command_action)
    semantic_action = Keyword.get(opts, :semantic_action)

    expected_semantic_action =
      if companion.action in [:complete, :void, :delete], do: companion.action, else: nil

    expected_evidence =
      evidence(context, companion.action, companion.root_action, payload)

    cond do
      companion.tenant_id != context.tenant_id ->
        {:error, :tenant_mismatch}

      companion.group_kind != context.group_kind ->
        {:error, :payment_application_group_kind_mismatch}

      companion.source_evidence != expected_evidence ->
        {:error, :payment_application_evidence_mismatch}

      command_action != companion.root_action ->
        {:error, :payment_application_root_action_mismatch}

      semantic_action != expected_semantic_action ->
        {:error, :payment_application_semantic_action_mismatch}

      true ->
        :ok
    end
  end

  defp evidence(context, action, root_action, payload) do
    normalized =
      payload
      |> CanonicalPayment.from_payload()
      |> CanonicalPayment.to_map()
      |> PaymentCodec.normalize_payload()

    state = %{
      "action" => Atom.to_string(action),
      "root_action" => Atom.to_string(root_action),
      "target_locator" => PaymentCodec.target_locator!(normalized),
      "tenant_id" => context.tenant_id
    }

    %{
      "digest" => Digest.component("payment-application-authority", state),
      "kind" => "payment_application_authority",
      "schema_version" => @schema_version,
      "state" => state
    }
  end

  defp lock_payment_target(tenant_id, locator) do
    ResourceWriter.target_lock_namespace(PaymentSpec, tenant_id)
    |> Repo.advisory_xact_lock(Digest.component("target-locator", locator, 8_192))
  end

  defp payment_target(%{root_action: :create}, tenant_id, locator) do
    case PaymentAdapter.locate_document(tenant_id, locator) do
      nil -> {:ok, nil}
      _existing -> {:error, :payment_application_create_target_exists}
    end
  end

  defp payment_target(%{root_action: action}, tenant_id, locator)
       when action in [:update, :complete] do
    case PaymentAdapter.locate_document(tenant_id, locator) do
      nil -> {:error, :payment_application_target_missing}
      payment -> {:ok, payment}
    end
  end

  defp lock_payment_head(_tenant_id, nil), do: :ok

  defp lock_payment_head(tenant_id, payment),
    do: Repo.document_version_xact_lock(tenant_id, payment.id)

  defp desired_allocations(_payload, action) when action in [:void, :delete], do: {:ok, %{}}

  defp desired_allocations(%{"status" => status}, _action) when status != "completed",
    do: {:ok, %{}}

  defp desired_allocations(payload, _action) do
    payload
    |> Map.get("allocations", [])
    |> Enum.reduce_while({:ok, %{}}, &put_desired_allocation/2)
  end

  defp put_desired_allocation(allocation, {:ok, desired}) do
    allocation_id = Map.get(allocation, "allocation_id")

    with {:ok, invoice_id} <-
           cast_uuid(Map.get(allocation, "invoice_id"), :payment_invoice_id_invalid),
         :ok <- require_allocation_id(allocation_id),
         :ok <- require_new_invoice_allocation(desired, invoice_id),
         {:ok, amount} <- positive_decimal(Map.get(allocation, "amount")) do
      exact = %{
        allocation: allocation,
        allocation_id: allocation_id,
        amount: amount,
        invoice_id: invoice_id
      }

      {:cont, {:ok, Map.put(desired, invoice_id, exact)}}
    else
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp require_allocation_id(id) when is_binary(id) and id != "", do: :ok
  defp require_allocation_id(_id), do: {:error, :payment_allocation_id_required}

  defp require_new_invoice_allocation(desired, invoice_id) do
    if Map.has_key?(desired, invoice_id),
      do: {:error, :payment_allocation_invoice_duplicate},
      else: :ok
  end

  defp payment_amount(payload) do
    case Decimal.cast(Map.get(payload, "amount")) do
      {:ok, amount} ->
        if Decimal.compare(amount, 0) == :gt,
          do: {:ok, amount},
          else: {:error, :payment_amount_invalid}

      :error ->
        {:error, :payment_amount_invalid}
    end
  end

  defp validate_payment_capacity(desired, payment_amount) do
    allocated =
      desired
      |> Map.values()
      |> Enum.reduce(Decimal.new(0), &Decimal.add(&1.amount, &2))

    if Decimal.compare(allocated, payment_amount) in [:lt, :eq],
      do: :ok,
      else: {:error, :payment_allocation_exceeds_payment}
  end

  defp payment_edges(_tenant_id, nil), do: []

  defp payment_edges(tenant_id, payment) do
    tenant_id
    |> payment_edges_query(payment)
    |> Repo.all()
  end

  defp lock_payment_edges(_tenant_id, nil), do: []

  defp lock_payment_edges(tenant_id, payment) do
    tenant_id
    |> payment_edges_query(payment)
    |> lock("FOR UPDATE")
    |> Repo.all()
  end

  defp payment_edges_query(tenant_id, payment) do
    DocumentEdge
    |> where(
      [edge],
      edge.tenant_id == ^tenant_id and edge.source_document_id == ^payment.id and
        edge.edge_type == :settles and edge.target_document_type == "invoice"
    )
    |> order_by([edge], asc: edge.target_document_id)
  end

  defp impacted_invoice_ids(existing, requested_ids) do
    existing_ids =
      existing
      |> Enum.filter(&active_edge?/1)
      |> Enum.map(& &1.target_document_id)

    (existing_ids ++ requested_ids)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp validate_locked_payment_edges(existing, desired, impacted_ids) do
    if impacted_invoice_ids(existing, Map.keys(desired)) == impacted_ids,
      do: :ok,
      else: {:error, :payment_application_edge_set_changed}
  end

  # Never acquire an extra row out of order if hooks changed the effective targets.
  defp locked_invoices(locked, ids) do
    invoices = Map.take(locked, ids)

    if map_size(invoices) == length(ids),
      do: {:ok, invoices},
      else: {:error, :payment_application_edge_set_changed}
  end

  # Take the final lock strength before the adapter authenticates dependencies
  # with FOR SHARE. Edits lock withdrawals and new allocations in one sorted set.
  defp lock_invoices(_tenant_id, []), do: {:ok, %{}}

  defp lock_invoices(tenant_id, invoice_ids) do
    invoices =
      Invoice
      |> where([invoice], invoice.tenant_id == ^tenant_id and invoice.id in ^invoice_ids)
      |> order_by([invoice], asc: invoice.id)
      |> lock("FOR UPDATE")
      |> Repo.all()

    if Enum.map(invoices, & &1.id) == invoice_ids do
      Enum.each(invoice_ids, &Repo.document_version_xact_lock(tenant_id, &1))
      {:ok, Map.new(invoices, &{&1.id, &1})}
    else
      {:error, :payment_invoice_dependency_missing}
    end
  end

  defp validate_invoice_customers(_payload, desired, _invoices)
       when map_size(desired) == 0,
       do: :ok

  defp validate_invoice_customers(payload, desired, invoices) do
    with {:ok, customer_id} <-
           cast_uuid(Map.get(payload, "customer_id"), :payment_customer_id_required),
         true <-
           desired
           |> Map.keys()
           |> Enum.all?(&(Map.fetch!(invoices, &1).customer_id == customer_id)) do
      :ok
    else
      false -> {:error, :payment_invoice_customer_mismatch}
      {:error, _reason} = error -> error
    end
  end

  defp check_bank_application(
         %{group_kind: kind},
         %Payment{source_system: "bank_transaction", status: :completed} = payment
       )
       when kind in [:ui, :api, :mcp],
       do: Backfill.FinancialProposals.Payment.check_bank_application(payment)

  defp check_bank_application(_context, _payment), do: :ok

  # Manual entries and bank matches have different command IDs and may lock
  # different invoices. Serialize them by receipt, then read the winner's
  # committed payment in a separate statement. Accepted retries bypass this
  # companion. External webhook ingestion keeps its own identity rules.
  defp check_receipt(
         %{group_kind: kind},
         %Payment{status: :completed, customer_id: customer, deposit_account_id: account} =
           payment,
         payload
       )
       when kind in [:ui, :api, :mcp] and not is_nil(customer) and not is_nil(account) do
    date = DateTime.to_date(payment.occurred_at)
    start = DateTime.new!(date, ~T[00:00:00])
    cutoff = DateTime.add(start, 1, :day)
    amount = Decimal.normalize(payment.amount)

    Repo.advisory_xact_lock(
      payment.tenant_id,
      {:receipt, customer, account, date, payment.currency, amount}
    )

    # Two different references distinguish equal-value receipts. A missing
    # reference (including on older bank matches) requires review.
    reference = receipt_reference(payload["reference_number"])
    references = other_receipt_references(payment, start, cutoff)

    if Enum.any?(references, &(is_nil(reference) or receipt_reference(&1) in [nil, reference])),
      do: {:error, :duplicate_payment},
      else: :ok
  end

  defp check_receipt(_context, _payment, _payload), do: :ok

  defp other_receipt_references(payment, start, cutoff) do
    opposite_source =
      if payment.source_system == "bank_transaction",
        do: dynamic([other], other.source_system != "bank_transaction"),
        else: dynamic([other], other.source_system == "bank_transaction")

    Repo.all(
      from(other in Payment,
        left_join: head in CanonicalVersion,
        on:
          head.tenant_id == other.tenant_id and head.document_id == other.id and head.latest and
            head.document_type in ["payment", "finance.payment"],
        where: is_nil(head.id) or head.version_type != :tombstone,
        where: other.tenant_id == ^payment.tenant_id,
        where: ^opposite_source,
        where: other.status == :completed,
        where: other.customer_id == ^payment.customer_id,
        where: other.deposit_account_id == ^payment.deposit_account_id,
        where: other.occurred_at >= ^start and other.occurred_at < ^cutoff,
        where: other.currency == ^payment.currency and other.amount == ^payment.amount,
        select: head.payload["reference_number"]
      )
    )
  end

  defp receipt_reference(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      reference -> String.downcase(reference)
    end
  end

  defp receipt_reference(_value), do: nil

  defp exact_invoice_heads(_tenant_id, invoices) when map_size(invoices) == 0, do: {:ok, %{}}

  defp exact_invoice_heads(tenant_id, invoices) do
    invoices
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn invoice_id, {:ok, heads} ->
      case StoredIntegrity.current_head(tenant_id, invoice_id, @invoice_document_types) do
        {:ok, %{version: head}} ->
          {:cont, {:ok, Map.put(heads, invoice_id, head)}}

        {:error, :stored_history_missing} ->
          {:halt, {:error, :payment_invoice_head_missing}}

        {:error, _reason} ->
          {:halt, {:error, :payment_invoice_head_integrity_invalid}}
      end
    end)
  end

  defp lock_incoming_edges(_tenant_id, []), do: []

  defp lock_incoming_edges(tenant_id, invoice_ids) do
    DocumentEdge
    |> where(
      [edge],
      edge.tenant_id == ^tenant_id and edge.target_document_id in ^invoice_ids and
        edge.edge_type == :settles and edge.target_document_type == "invoice"
    )
    |> order_by([edge], asc: edge.target_document_id, asc: edge.source_document_id)
    |> lock("FOR UPDATE")
    |> Repo.all()
  end

  defp validate_active_edge_amounts(edges) do
    edges
    |> Enum.filter(&active_edge?/1)
    |> Enum.reduce_while(:ok, fn edge, :ok ->
      case edge_amount(get_in(edge.metadata || %{}, ["amount"])) do
        {:ok, _amount} -> {:cont, :ok}
        {:error, _reason} -> {:halt, {:error, :payment_settlement_edge_amount_invalid}}
      end
    end)
  end

  defp build_plans(payment, existing, desired, invoices, heads, incoming) do
    payment_id = payment && payment.id
    existing_by_invoice = Map.new(existing, &{&1.target_document_id, &1})

    impacted_ids =
      existing
      |> impacted_invoice_ids(Map.keys(desired))

    impacted_ids
    |> Enum.reduce_while(
      {:ok, []},
      &build_invoice_plan(
        &1,
        &2,
        payment_id,
        existing_by_invoice,
        desired,
        invoices,
        heads,
        incoming
      )
    )
    |> case do
      {:ok, plans} -> {:ok, Enum.sort_by(plans, & &1.invoice.id)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_invoice_plan(
         invoice_id,
         {:ok, plans},
         payment_id,
         existing_by_invoice,
         desired,
         invoices,
         heads,
         incoming
       ) do
    invoice = Map.fetch!(invoices, invoice_id)
    edge = Map.get(existing_by_invoice, invoice_id)
    requested = Map.get(desired, invoice_id)
    change = edge_change(edge, requested)

    active_edges =
      incoming
      |> Enum.filter(fn candidate ->
        candidate.target_document_id == invoice_id and active_edge?(candidate)
      end)

    other_edges = Enum.reject(active_edges, &(&1.source_document_id == payment_id))

    with {:ok, recorded_paid} <- sum_edge_amounts(active_edges),
         :ok <- SettlementValidation.paid_projection(:payment, invoice, recorded_paid, change),
         {:ok, other_paid} <- sum_edge_amounts(other_edges),
         {:ok, plan} <-
           invoice_plan(
             invoice_id,
             invoice,
             edge,
             requested,
             change,
             Map.fetch!(heads, invoice_id),
             other_paid
           ) do
      next_plans = if change == :none, do: plans, else: [plan | plans]
      {:cont, {:ok, next_plans}}
    else
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp invoice_plan(invoice_id, invoice, edge, requested, change, head, other_paid) do
    requested_amount = if requested, do: requested.amount, else: Decimal.new(0)
    remaining = Decimal.sub(invoice.total_amount, other_paid)

    if Decimal.compare(requested_amount, remaining) in [:lt, :eq] do
      {:ok,
       %{
         change: change,
         edge: edge,
         head: head,
         invoice: invoice,
         requested: requested,
         total_paid: Decimal.add(other_paid, requested_amount)
       }}
    else
      {:error, {:payment_allocation_exceeds_invoice_balance, invoice_id}}
    end
  end

  defp edge_change(nil, nil), do: :none
  defp edge_change(nil, _requested), do: :activate

  defp edge_change(edge, nil) do
    if active_edge?(edge), do: :withdraw, else: :none
  end

  defp edge_change(edge, requested) do
    amount = get_in(edge.metadata || %{}, ["amount"])
    allocation_id = get_in(edge.metadata || %{}, ["allocation_id"])

    with true <- active_edge?(edge),
         {:ok, persisted_amount} <- edge_amount(amount),
         true <- Decimal.compare(persisted_amount, requested.amount) == :eq,
         true <- allocation_id == requested.allocation_id do
      :none
    else
      _changed -> :update
    end
  end

  defp sum_edge_amounts(edges) do
    Enum.reduce_while(edges, {:ok, Decimal.new(0)}, fn edge, {:ok, total} ->
      case edge_amount(get_in(edge.metadata || %{}, ["amount"])) do
        {:ok, amount} -> {:cont, {:ok, Decimal.add(total, amount)}}
        {:error, _reason} -> {:halt, {:error, :payment_settlement_edge_amount_invalid}}
      end
    end)
  end

  defp reconcile_invoice(
         companion,
         application_evidence,
         context,
         actor,
         root_mutation,
         plan
       ) do
    with {:ok, edge, first_notifications} <-
           project_edge(
             application_evidence,
             context,
             actor,
             root_mutation,
             plan
           ),
         :ok <- maybe_inject_fault(companion, {:after_edge, plan.invoice.id}),
         {:ok, head} <-
           ensure_invoice_document_type(
             context,
             actor,
             root_mutation,
             plan.invoice,
             plan.head
           ),
         {:ok, child} <-
           persist_invoice_child(
             context,
             actor,
             root_mutation,
             plan,
             head
           ),
         :ok <- maybe_inject_fault(companion, {:after_invoice, plan.invoice.id}),
         {:ok, final_notifications} <-
           authenticate_edge_child(
             context,
             actor,
             edge,
             child
           ) do
      {:ok, first_notifications ++ final_notifications, child}
    end
  end

  defp project_edge(
         application_evidence,
         context,
         actor,
         root_mutation,
         %{change: :withdraw} = plan
       ) do
    metadata =
      (plan.edge.metadata || %{})
      |> Map.put("application_status", @withdrawn_status)
      |> Map.put("application_evidence_digest", application_evidence["digest"])
      |> Map.put("payment_mutation_id", root_mutation.id)
      |> Map.put("withdrawn_amount", get_in(plan.edge.metadata || %{}, ["amount"]))
      |> Map.put("withdrawal_mutation_id", root_mutation.id)
      |> Map.delete("invoice_mutation_id")
      |> Map.delete("invoice_version_id")

    update_edge(plan.edge, metadata, context.tenant_id, actor)
  end

  defp project_edge(application_evidence, context, actor, root_mutation, plan) do
    requested = plan.requested

    metadata =
      ((plan.edge && plan.edge.metadata) || %{})
      |> Map.put("allocation_id", requested.allocation_id)
      |> Map.put("allocated_at", Map.get(requested.allocation, "allocated_at"))
      |> Map.put("amount", decimal_string(requested.amount))
      |> Map.put("application_status", @active_status)
      |> Map.put("application_evidence_digest", application_evidence["digest"])
      |> Map.put("payment_mutation_id", root_mutation.id)
      |> Map.delete("withdrawal_mutation_id")
      |> Map.delete("withdrawn_amount")
      |> Map.delete("invoice_mutation_id")
      |> Map.delete("invoice_version_id")

    attrs = %{
      tenant_id: context.tenant_id,
      source_document_id: root_mutation.document_id,
      source_document_type: "payment",
      target_document_id: plan.invoice.id,
      target_document_type: "invoice",
      edge_type: :settles,
      source_system: "payment_application",
      source_ref: requested.allocation_id,
      metadata: metadata
    }

    create_edge(attrs, context.tenant_id, actor)
  end

  defp ensure_invoice_document_type(
         _context,
         _actor,
         _root_mutation,
         _invoice,
         %{
           document_type: "finance.invoice"
         } = head
       ),
       do: {:ok, head}

  defp ensure_invoice_document_type(context, actor, root_mutation, invoice, %{
         document_type: "invoice"
       }) do
    event_key =
      "#{context.idempotency_key}:invoice:#{invoice.id}:document-type-transition"

    with {:ok, event} <-
           DocumentTypeTransition.event_context(
             context,
             invoice.id,
             "invoice",
             event_key,
             causation_mutation_id: root_mutation.id,
             root_mutation_id: root_mutation.id
           ),
         {:ok, _transition} <-
           DocumentTypeTransition.transition(
             %{id: context.tenant_id},
             invoice.id,
             "invoice",
             context,
             event,
             actor: actor,
             finalize_group?: false
           ),
         {:ok, %{version: head}} <-
           StoredIntegrity.current_head(
             context.tenant_id,
             invoice.id,
             @invoice_document_types
           ) do
      {:ok, head}
    end
  end

  defp ensure_invoice_document_type(_context, _actor, _root_mutation, _invoice, _head),
    do: {:error, :payment_invoice_head_document_type_invalid}

  defp persist_invoice_child(context, actor, root_mutation, plan, head) do
    payload =
      head.payload
      |> Map.put("invoice_id", plan.invoice.source_id)
      |> Map.put("source_id", plan.invoice.source_id)
      |> Map.put("source_system", plan.invoice.source_system)
      |> Map.put("connection_id", plan.invoice.connection_id)
      |> Map.put("amount_paid", decimal_string(plan.total_paid))

    event_key = "#{context.idempotency_key}:invoice:#{plan.invoice.id}:payment-application"

    with {:ok, event} <-
           ResourcePropagation.event_context(
             :invoice,
             context,
             payload,
             event_key,
             target_document_id: plan.invoice.id,
             causation_mutation_id: root_mutation.id,
             root_mutation_id: root_mutation.id
           ),
         {:ok, result} <-
           ReactorHelpers.process_with_reactor(
             InvoiceReactor,
             %{id: context.tenant_id},
             payload,
             "inbound.invoice",
             actor: actor,
             command_action: :update_balance,
             default_connection?: false,
             finalize_mutation_group?: false,
             mutation_context: context,
             mutation_event: event,
             quarantine?: false,
             reactor_async?: false,
             semantic_action: :update_balance,
             workflow_tracking?: false
           ) do
      {:ok,
       %{
         invoice_id: plan.invoice.id,
         mutation_id: result.mutation_id,
         outcome: result.mutation_outcome,
         version_id: result.document_version_id
       }}
    end
  end

  defp authenticate_edge_child(context, actor, edge, child) do
    metadata =
      (edge.metadata || %{})
      |> Map.put("invoice_mutation_id", child.mutation_id)
      |> Map.put("invoice_version_id", child.version_id)

    case update_edge(edge, metadata, context.tenant_id, actor) do
      {:ok, _edge, notifications} -> {:ok, notifications}
      {:error, _reason} = error -> error
    end
  end

  defp create_edge(attrs, tenant_id, actor) do
    opts =
      [tenant: tenant_id, return_notifications?: true]
      |> maybe_put(:actor, actor)

    case Document.create_document_edge(attrs, opts) do
      {:ok, edge, notifications} -> {:ok, edge, notifications}
      {:ok, edge} -> {:ok, edge, []}
      {:error, reason} -> {:error, {:payment_application_edge_failed, reason}}
    end
  end

  defp update_edge(edge, metadata, tenant_id, actor) do
    opts =
      [tenant: tenant_id, return_notifications?: true]
      |> maybe_put(:actor, actor)

    case Document.update_document_edge_metadata(edge, %{metadata: metadata}, opts) do
      {:ok, updated, notifications} -> {:ok, updated, notifications}
      {:ok, updated} -> {:ok, updated, []}
      {:error, reason} -> {:error, {:payment_application_edge_failed, reason}}
    end
  end

  defp active_edge?(%{metadata: metadata}) do
    metadata = metadata || %{}
    Map.get(metadata, "application_status") != @withdrawn_status
  end

  defp positive_decimal(value) do
    case Decimal.cast(value) do
      {:ok, decimal} ->
        if Decimal.compare(decimal, 0) == :gt,
          do: {:ok, decimal},
          else: {:error, :payment_allocation_amount_invalid}

      :error ->
        {:error, :payment_allocation_amount_invalid}
    end
  end

  defp edge_amount(value) when value in [nil, ""], do: {:ok, Decimal.new(0)}
  defp edge_amount(value), do: non_negative_decimal(value)

  defp non_negative_decimal(value) do
    case Decimal.cast(value) do
      {:ok, decimal} ->
        if Decimal.compare(decimal, 0) in [:gt, :eq],
          do: {:ok, decimal},
          else: {:error, :payment_settlement_edge_amount_invalid}

      :error ->
        {:error, :payment_settlement_edge_amount_invalid}
    end
  end

  defp cast_uuid(value, reason) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, reason}
    end
  end

  defp decimal_string(decimal),
    do: decimal |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp maybe_inject_fault(%{fault_stage: stage}, stage),
    do: {:error, {:payment_application_fault, stage}}

  defp maybe_inject_fault(_companion, _stage), do: :ok

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
