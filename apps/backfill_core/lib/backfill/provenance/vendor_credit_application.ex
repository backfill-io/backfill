# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.VendorCreditApplication do
  @moduledoc """
  Atomic settlement projection for authenticated VendorCredit commands.

  The VendorCredit mutation is always the root. This companion locks the exact VendorCredit
  target before the root effect, then derives application evidence from the
  authenticated post-hook root payload and locks the exact VendorBill heads and
  settlement edges before final acceptance. It reconciles additions, changes, and
  withdrawals and appends deterministic VendorBill balance children with authenticated
  parent/root mutation links in the same database transaction.

  `DocumentEdge` remains the current graph projection. Its metadata points back to
  the VendorCredit root and reciprocal VendorBill child occurrences, while immutable
  VendorCredit/VendorBill versions and mutations retain the complete A-B-A history.
  """

  import Ecto.Query

  alias Backfill.Domains.Document
  alias Backfill.Inbound.Finance.ReactorHelpers

  alias Backfill.Provenance.{
    Digest,
    DocumentTypeTransition,
    MutationContext,
    ResourceAtomicCompanion,
    ResourcePropagation,
    ResourceWriter,
    StoredIntegrity,
    VendorBillPaymentAuthority
  }

  alias Backfill.Provenance.Adapters.VendorCredit, as: VendorCreditAdapter
  alias Backfill.Provenance.Codecs.VendorCredit, as: VendorCreditCodec
  alias Backfill.Provenance.Specs.VendorBill, as: VendorBillSpec
  alias Backfill.Provenance.Specs.VendorCredit, as: VendorCreditSpec
  alias Backfill.Repo
  alias Backfill.Resources.DocumentEdge
  alias Backfill.Resources.Finance.{VendorBill, VendorCredit}

  @behaviour ResourceAtomicCompanion

  @schema_version 1
  @active_status "active"
  @withdrawn_status "withdrawn"
  @vendor_bill_document_types ["finance.vendor_bill", "vendor_bill"]

  @enforce_keys [
    :tenant_id,
    :group_kind,
    :action,
    :root_action,
    :source_evidence
  ]
  defstruct @enforce_keys ++ [:fault_stage, :expected_bill_updated_at]

  @type t :: %__MODULE__{
          tenant_id: Ecto.UUID.t(),
          group_kind: atom(),
          action: atom(),
          root_action: :create | :update,
          source_evidence: map(),
          fault_stage: term(),
          expected_bill_updated_at: DateTime.t() | nil
        }

  @doc "Builds the server-owned application companion for one accepted VendorCredit root."
  @spec new(MutationContext.t(), atom(), :create | :update, map(), keyword()) :: t()
  def new(
        %MutationContext{} = context,
        action,
        root_action,
        payload,
        opts \\ []
      )
      when is_atom(action) and root_action in [:create, :update] and is_map(payload) do
    %__MODULE__{
      tenant_id: context.tenant_id,
      group_kind: context.group_kind,
      action: action,
      root_action: root_action,
      source_evidence:
        evidence(
          context,
          action,
          root_action,
          payload,
          Keyword.get(opts, :base_applications, []),
          Keyword.get(opts, :desired_applications, [])
        ),
      fault_stage: Keyword.get(opts, :vendor_credit_application_fault),
      expected_bill_updated_at: Keyword.get(opts, :expected_bill_updated_at)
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
          spec: VendorCreditSpec,
          target_locator: locator
        }
      ) do
    with :ok <- validate_context(companion, context, payload, opts),
         :ok <- lock_vendor_credit_target(context.tenant_id, locator),
         {:ok, vendor_credit} <- vendor_credit_target(companion, context.tenant_id, locator),
         :ok <- lock_vendor_credit_head(context.tenant_id, vendor_credit),
         :ok <- validate_credit_approval(companion.action, vendor_credit) do
      {:ok,
       %{
         actor: Keyword.get(opts, :actor),
         context: context,
         vendor_credit: vendor_credit
       }}
    end
  end

  def prepare_atomic(_companion, _context, _claim),
    do: {:error, :vendor_credit_application_companion_invalid}

  defp validate_credit_approval(:apply, %VendorCredit{approval_status: :approved}), do: :ok
  defp validate_credit_approval(:apply, _credit), do: {:error, :vendor_credit_approval_required}
  defp validate_credit_approval(_action, _credit), do: :ok

  @impl ResourceAtomicCompanion
  def complete_atomic(
        %__MODULE__{} = companion,
        %{context: context, vendor_credit: prepared_vendor_credit, actor: actor},
        %{mutation: root_mutation} = effect
      ) do
    with :ok <- maybe_inject_fault(companion, :after_vendor_credit),
         {:ok, payload, application_evidence} <-
           effective_application(companion, root_mutation),
         {:ok, vendor_credit} <-
           effective_vendor_credit(
             effect,
             prepared_vendor_credit,
             context.tenant_id,
             root_mutation
           ),
         {:ok, desired} <- desired_allocations(application_evidence, companion.action),
         {:ok, vendor_credit_amount} <- vendor_credit_amount(payload),
         :ok <- validate_vendor_credit_capacity(desired, vendor_credit_amount),
         :ok <- validate_root_projection(payload, desired, vendor_credit_amount),
         edge_snapshot <- vendor_credit_edges(context.tenant_id, vendor_credit),
         impacted_ids <- impacted_bill_ids(edge_snapshot, desired),
         {:ok, vendor_bills} <- lock_vendor_bills(context.tenant_id, impacted_ids),
         existing <- lock_vendor_credit_edges(context.tenant_id, vendor_credit),
         :ok <- validate_locked_vendor_credit_edges(existing, desired, impacted_ids),
         :ok <- validate_base_applications(companion, vendor_credit, existing),
         :ok <- validate_vendor_bill_authority(payload, desired, vendor_bills),
         {:ok, heads} <- exact_vendor_bill_heads(context.tenant_id, vendor_bills),
         incoming <- lock_incoming_edges(context.tenant_id, impacted_ids),
         :ok <- validate_active_edge_amounts(incoming),
         {:ok, plans} <-
           build_plans(vendor_credit, existing, desired, vendor_bills, heads, incoming),
         :ok <- validate_create_plan(companion, plans),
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
    do: {:error, :vendor_credit_application_companion_invalid}

  # Check the actual locked bill before settling. A missing historical edge
  # must never cause this command to overwrite a previously paid balance.
  defp validate_create_plan(%{root_action: :update}, _plans), do: :ok

  defp validate_create_plan(%{expected_bill_updated_at: expected}, [
         %{vendor_bill: bill, total_paid: paid, requested: %{amount: amount}}
       ]) do
    previous_paid = Decimal.sub(paid, amount)
    remaining = Decimal.sub(bill.total_amount, previous_paid)

    if bill.approval_status == :approved and
         bill.payment_status in [nil, :unpaid, :partially_paid] and
         bill.updated_at == expected and Decimal.equal?(bill.amount_paid || 0, previous_paid) and
         Decimal.equal?(bill.amount_remaining || remaining, remaining),
       do: :ok,
       else: {:error, :vendor_credit_bill_changed}
  end

  defp validate_create_plan(_companion, _plans), do: {:error, :vendor_credit_bill_invalid}

  defp reconcile_plans(plans, companion, evidence, context, actor, root_mutation) do
    Enum.reduce_while(plans, {:ok, [], []}, fn plan, {:ok, notifications, children} ->
      case reconcile_vendor_bill(companion, evidence, context, actor, root_mutation, plan) do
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
           VendorCreditCodec.application_evidence(companion.source_evidence, payload),
         true <- stored_evidence == expected_evidence do
      {:ok, payload, stored_evidence}
    else
      false -> {:error, :vendor_credit_application_evidence_mismatch}
      {:error, _reason} = error -> error
      _invalid -> {:error, :vendor_credit_application_evidence_missing}
    end
  end

  defp effective_vendor_credit(
         %{document: %VendorCredit{} = vendor_credit},
         prepared_vendor_credit,
         tenant_id,
         root_mutation
       ) do
    with true <- vendor_credit.tenant_id == tenant_id,
         true <- vendor_credit.id == root_mutation.document_id,
         true <- is_nil(prepared_vendor_credit) or prepared_vendor_credit.id == vendor_credit.id do
      {:ok, vendor_credit}
    else
      false -> {:error, :vendor_credit_application_target_mismatch}
    end
  end

  defp effective_vendor_credit(_effect, _prepared_vendor_credit, _tenant_id, _root_mutation),
    do: {:error, :vendor_credit_application_target_missing}

  defp validate_context(companion, context, payload, opts) do
    command_action = Keyword.get(opts, :command_action)
    semantic_action = Keyword.get(opts, :semantic_action)

    expected_semantic_action =
      case companion.action do
        action when action in [:void, :delete] -> action
        action when action in [:apply, :unapply] -> :update_application_balance
        _action -> nil
      end

    expected_evidence =
      evidence(
        context,
        companion.action,
        companion.root_action,
        payload,
        get_in(companion.source_evidence, ["state", "base_allocations"]) || [],
        get_in(companion.source_evidence, ["state", "allocations"]) || []
      )

    validations = [
      {companion.tenant_id == context.tenant_id, :tenant_mismatch},
      {companion.group_kind == context.group_kind,
       :vendor_credit_application_group_kind_mismatch},
      {companion.source_evidence == expected_evidence,
       :vendor_credit_application_evidence_mismatch},
      {command_action == companion.root_action, :vendor_credit_application_root_action_mismatch},
      {semantic_action == expected_semantic_action,
       :vendor_credit_application_semantic_action_mismatch}
    ]

    case Enum.find(validations, fn {valid?, _reason} -> not valid? end) do
      nil -> :ok
      {_valid?, reason} -> {:error, reason}
    end
  end

  defp evidence(context, action, root_action, payload, base_applications, applications) do
    normalized = VendorCreditCodec.normalize_payload(payload)

    state = %{
      "action" => Atom.to_string(action),
      "allocations" => normalize_applications(applications),
      "base_allocations" => normalize_applications(base_applications),
      "root_action" => Atom.to_string(root_action),
      "target_locator" => VendorCreditCodec.target_locator!(normalized),
      "tenant_id" => context.tenant_id
    }

    %{
      "digest" => Digest.component("vendor-credit-application-authority", state),
      "kind" => "vendor_credit_application_authority",
      "schema_version" => @schema_version,
      "state" => state
    }
  end

  defp lock_vendor_credit_target(tenant_id, locator) do
    ResourceWriter.target_lock_namespace(VendorCreditSpec, tenant_id)
    |> Repo.advisory_xact_lock(Digest.component("target-locator", locator, 8_192))
  end

  defp vendor_credit_target(%{root_action: :create}, tenant_id, locator) do
    case VendorCreditAdapter.locate_document(tenant_id, locator) do
      nil -> {:ok, nil}
      _existing -> {:error, :vendor_credit_application_create_target_exists}
    end
  end

  defp vendor_credit_target(%{root_action: :update}, tenant_id, locator) do
    case VendorCreditAdapter.locate_document(tenant_id, locator) do
      nil -> {:error, :vendor_credit_application_target_missing}
      vendor_credit -> {:ok, vendor_credit}
    end
  end

  defp lock_vendor_credit_head(_tenant_id, nil), do: :ok

  defp lock_vendor_credit_head(tenant_id, vendor_credit),
    do: Repo.document_version_xact_lock(tenant_id, vendor_credit.id)

  defp desired_allocations(_evidence, action) when action in [:void, :delete], do: {:ok, %{}}

  defp desired_allocations(evidence, _action) do
    evidence
    |> get_in(["state", "allocations"])
    |> List.wrap()
    |> Enum.reduce_while({:ok, %{}}, &put_desired_allocation/2)
  end

  defp put_desired_allocation(allocation, {:ok, desired}) do
    allocation_id = Map.get(allocation, "allocation_id")

    with {:ok, bill_id} <-
           cast_uuid(Map.get(allocation, "bill_id"), :vendor_credit_bill_id_invalid),
         :ok <- require_allocation_id(allocation_id),
         :ok <- require_new_vendor_bill_allocation(desired, bill_id),
         {:ok, amount} <- positive_decimal(Map.get(allocation, "amount")) do
      exact = %{
        allocation: allocation,
        allocation_id: allocation_id,
        amount: amount,
        bill_id: bill_id
      }

      {:cont, {:ok, Map.put(desired, bill_id, exact)}}
    else
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp require_allocation_id(id) when is_binary(id) and id != "", do: :ok
  defp require_allocation_id(_id), do: {:error, :vendor_credit_allocation_id_required}

  defp require_new_vendor_bill_allocation(desired, bill_id) do
    if Map.has_key?(desired, bill_id),
      do: {:error, :vendor_credit_allocation_vendor_bill_duplicate},
      else: :ok
  end

  defp vendor_credit_amount(payload) do
    case Decimal.cast(Map.get(payload, "total_amount")) do
      {:ok, amount} ->
        if Decimal.compare(amount, 0) == :gt,
          do: {:ok, amount},
          else: {:error, :vendor_credit_amount_invalid}

      :error ->
        {:error, :vendor_credit_amount_invalid}
    end
  end

  defp validate_vendor_credit_capacity(desired, vendor_credit_amount) do
    allocated =
      desired
      |> Map.values()
      |> Enum.reduce(Decimal.new(0), &Decimal.add(&1.amount, &2))

    if Decimal.compare(allocated, vendor_credit_amount) in [:lt, :eq],
      do: :ok,
      else: {:error, :vendor_credit_allocation_exceeds_vendor_credit}
  end

  defp validate_root_projection(payload, desired, vendor_credit_amount) do
    applied =
      desired
      |> Map.values()
      |> Enum.reduce(Decimal.new(0), &Decimal.add(&1.amount, &2))

    remaining = Decimal.sub(vendor_credit_amount, applied)

    expected_status =
      cond do
        Decimal.compare(applied, 0) == :eq -> "open"
        Decimal.compare(remaining, 0) in [:lt, :eq] -> "applied"
        true -> "partially_applied"
      end

    with {:ok, payload_applied} <- Decimal.cast(Map.get(payload, "amount_applied")),
         {:ok, payload_remaining} <- Decimal.cast(Map.get(payload, "amount_remaining")),
         true <- Decimal.compare(payload_applied, applied) == :eq,
         true <- Decimal.compare(payload_remaining, remaining) == :eq,
         true <- to_string(Map.get(payload, "application_status")) == expected_status do
      :ok
    else
      _invalid -> {:error, :vendor_credit_application_projection_mismatch}
    end
  end

  defp vendor_credit_edges(_tenant_id, nil), do: []

  defp vendor_credit_edges(tenant_id, vendor_credit) do
    tenant_id
    |> vendor_credit_edges_query(vendor_credit)
    |> Repo.all()
  end

  defp lock_vendor_credit_edges(_tenant_id, nil), do: []

  defp lock_vendor_credit_edges(tenant_id, vendor_credit) do
    tenant_id
    |> vendor_credit_edges_query(vendor_credit)
    |> lock("FOR UPDATE")
    |> Repo.all()
  end

  defp vendor_credit_edges_query(tenant_id, vendor_credit) do
    DocumentEdge
    |> where(
      [edge],
      edge.tenant_id == ^tenant_id and edge.source_document_id == ^vendor_credit.id and
        edge.edge_type == :settles and edge.target_document_type == "vendor_bill"
    )
    |> order_by([edge], asc: edge.target_document_id)
  end

  defp impacted_bill_ids(existing, desired) do
    existing_ids =
      existing
      |> Enum.filter(&active_edge?/1)
      |> Enum.map(& &1.target_document_id)

    (existing_ids ++ Map.keys(desired))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp validate_locked_vendor_credit_edges(existing, desired, impacted_ids) do
    if impacted_bill_ids(existing, desired) == impacted_ids,
      do: :ok,
      else: {:error, :vendor_credit_application_edge_set_changed}
  end

  defp validate_base_applications(companion, vendor_credit, existing) do
    expected =
      get_in(companion.source_evidence, ["state", "base_allocations"])
      |> List.wrap()
      |> Enum.map(&Map.drop(&1, ["allocated_at"]))

    actual =
      existing
      |> Enum.filter(&active_edge?/1)
      |> Enum.map(fn edge ->
        %{
          "allocation_id" =>
            get_in(edge.metadata || %{}, ["allocation_id"]) ||
              allocation_id(vendor_credit.id, edge.target_document_id),
          "amount" => normalized_decimal(get_in(edge.metadata || %{}, ["amount"])),
          "bill_id" => normalized_uuid(edge.target_document_id)
        }
      end)
      |> Enum.sort_by(&{&1["bill_id"], &1["allocation_id"]})

    if expected == actual,
      do: :ok,
      else: {:error, :vendor_credit_application_base_changed}
  end

  defp lock_vendor_bills(_tenant_id, []), do: {:ok, %{}}

  defp lock_vendor_bills(tenant_id, bill_ids) do
    vendor_bills =
      VendorBill
      |> where([vendor_bill], vendor_bill.tenant_id == ^tenant_id and vendor_bill.id in ^bill_ids)
      |> order_by([vendor_bill], asc: vendor_bill.id)
      |> lock("FOR UPDATE")
      |> Repo.all()

    if Enum.map(vendor_bills, & &1.id) == bill_ids do
      Enum.each(bill_ids, &Repo.document_version_xact_lock(tenant_id, &1))
      {:ok, Map.new(vendor_bills, &{&1.id, &1})}
    else
      {:error, :vendor_credit_vendor_bill_dependency_missing}
    end
  end

  defp validate_vendor_bill_authority(_payload, desired, _vendor_bills)
       when map_size(desired) == 0,
       do: :ok

  defp validate_vendor_bill_authority(payload, desired, vendor_bills) do
    with {:ok, vendor_id} <-
           cast_uuid(Map.get(payload, "vendor_id"), :vendor_credit_vendor_id_required),
         currency when is_binary(currency) <- Map.get(payload, "currency") do
      cond do
        not Enum.all?(
          Map.keys(desired),
          &(Map.fetch!(vendor_bills, &1).vendor_id == vendor_id)
        ) ->
          {:error, :vendor_credit_vendor_bill_vendor_mismatch}

        not Enum.all?(
          Map.keys(desired),
          &(Map.fetch!(vendor_bills, &1).currency == currency)
        ) ->
          {:error, :vendor_credit_vendor_bill_currency_mismatch}

        true ->
          :ok
      end
    else
      nil -> {:error, :vendor_credit_currency_required}
      {:error, _reason} = error -> error
    end
  end

  defp exact_vendor_bill_heads(_tenant_id, vendor_bills) when map_size(vendor_bills) == 0,
    do: {:ok, %{}}

  defp exact_vendor_bill_heads(tenant_id, vendor_bills) do
    vendor_bills
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn bill_id, {:ok, heads} ->
      case StoredIntegrity.current_head(tenant_id, bill_id, @vendor_bill_document_types) do
        {:ok, %{version: head}} ->
          {:cont, {:ok, Map.put(heads, bill_id, head)}}

        {:error, :stored_history_missing} ->
          {:halt, {:error, :vendor_credit_vendor_bill_head_missing}}

        {:error, _reason} ->
          {:halt, {:error, :vendor_credit_vendor_bill_head_integrity_invalid}}
      end
    end)
  end

  defp lock_incoming_edges(_tenant_id, []), do: []

  defp lock_incoming_edges(tenant_id, bill_ids) do
    DocumentEdge
    |> where(
      [edge],
      edge.tenant_id == ^tenant_id and edge.target_document_id in ^bill_ids and
        edge.edge_type == :settles and edge.target_document_type == "vendor_bill"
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
        {:error, _reason} -> {:halt, {:error, :vendor_credit_settlement_edge_amount_invalid}}
      end
    end)
  end

  defp build_plans(vendor_credit, existing, desired, vendor_bills, heads, incoming) do
    vendor_credit_id = vendor_credit && vendor_credit.id
    existing_by_vendor_bill = Map.new(existing, &{&1.target_document_id, &1})

    impacted_ids =
      existing
      |> impacted_bill_ids(desired)

    impacted_ids
    |> Enum.reduce_while(
      {:ok, []},
      &build_vendor_bill_plan(
        &1,
        &2,
        vendor_credit_id,
        existing_by_vendor_bill,
        desired,
        vendor_bills,
        heads,
        incoming
      )
    )
    |> case do
      {:ok, plans} -> {:ok, Enum.sort_by(plans, & &1.vendor_bill.id)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp build_vendor_bill_plan(
         bill_id,
         {:ok, plans},
         vendor_credit_id,
         existing_by_vendor_bill,
         desired,
         vendor_bills,
         heads,
         incoming
       ) do
    vendor_bill = Map.fetch!(vendor_bills, bill_id)
    edge = Map.get(existing_by_vendor_bill, bill_id)
    requested = Map.get(desired, bill_id)
    change = edge_change(edge, requested)

    other_edges =
      incoming
      |> Enum.filter(fn candidate ->
        candidate.target_document_id == bill_id and active_edge?(candidate) and
          candidate.source_document_id != vendor_credit_id
      end)

    with {:ok, other_paid} <- sum_edge_amounts(other_edges),
         {:ok, plan} <-
           vendor_bill_plan(
             bill_id,
             vendor_bill,
             edge,
             requested,
             change,
             Map.fetch!(heads, bill_id),
             other_paid
           ) do
      next_plans = if change == :none, do: plans, else: [plan | plans]
      {:cont, {:ok, next_plans}}
    else
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp vendor_bill_plan(bill_id, vendor_bill, edge, requested, change, head, other_paid) do
    requested_amount = if requested, do: requested.amount, else: Decimal.new(0)
    remaining = Decimal.sub(vendor_bill.total_amount, other_paid)

    if Decimal.compare(requested_amount, remaining) in [:lt, :eq] do
      {:ok,
       %{
         change: change,
         edge: edge,
         head: head,
         vendor_bill: vendor_bill,
         requested: requested,
         total_paid: Decimal.add(other_paid, requested_amount)
       }}
    else
      {:error, {:vendor_credit_allocation_exceeds_vendor_bill_balance, bill_id}}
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
        {:error, _reason} -> {:halt, {:error, :vendor_credit_settlement_edge_amount_invalid}}
      end
    end)
  end

  defp reconcile_vendor_bill(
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
         :ok <- maybe_inject_fault(companion, {:after_edge, plan.vendor_bill.id}),
         {:ok, head} <-
           ensure_vendor_bill_document_type(
             context,
             actor,
             root_mutation,
             plan.vendor_bill,
             plan.head
           ),
         {:ok, child} <-
           persist_vendor_bill_child(
             context,
             actor,
             root_mutation,
             plan,
             head
           ),
         :ok <- maybe_inject_fault(companion, {:after_vendor_bill, plan.vendor_bill.id}),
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
      |> Map.put("vendor_credit_mutation_id", root_mutation.id)
      |> Map.put("withdrawn_amount", get_in(plan.edge.metadata || %{}, ["amount"]))
      |> Map.put("withdrawal_mutation_id", root_mutation.id)
      |> Map.delete("vendor_bill_mutation_id")
      |> Map.delete("vendor_bill_version_id")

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
      |> Map.put("vendor_credit_mutation_id", root_mutation.id)
      |> Map.delete("withdrawal_mutation_id")
      |> Map.delete("withdrawn_amount")
      |> Map.delete("vendor_bill_mutation_id")
      |> Map.delete("vendor_bill_version_id")

    attrs = %{
      tenant_id: context.tenant_id,
      source_document_id: root_mutation.document_id,
      source_document_type: "vendor_credit",
      target_document_id: plan.vendor_bill.id,
      target_document_type: "vendor_bill",
      edge_type: :settles,
      source_system: "vendor_credit_application",
      source_ref: requested.allocation_id,
      metadata: metadata
    }

    create_edge(attrs, context.tenant_id, actor)
  end

  defp ensure_vendor_bill_document_type(
         _context,
         _actor,
         _root_mutation,
         _vendor_bill,
         %{
           document_type: "finance.vendor_bill"
         } = head
       ),
       do: {:ok, head}

  defp ensure_vendor_bill_document_type(context, actor, root_mutation, vendor_bill, %{
         document_type: "vendor_bill"
       }) do
    DocumentTypeTransition.transition_vendor_bill_child(
      context,
      actor,
      root_mutation.id,
      vendor_bill.id
    )
  end

  defp ensure_vendor_bill_document_type(_context, _actor, _root_mutation, _vendor_bill, _head),
    do: {:error, :vendor_credit_vendor_bill_head_document_type_invalid}

  defp persist_vendor_bill_child(context, actor, root_mutation, plan, head) do
    payload =
      head.payload
      |> Map.put("bill_id", plan.vendor_bill.source_id)
      |> Map.put("source_id", plan.vendor_bill.source_id)
      |> Map.put("source_system", plan.vendor_bill.source_system)
      |> Map.put("connection_id", plan.vendor_bill.connection_id)
      |> Map.put("amount_paid", decimal_string(plan.total_paid))

    event_key =
      "#{context.idempotency_key}:vendor_bill:#{plan.vendor_bill.id}:vendor-credit-application"

    target_locator = Backfill.Provenance.Codecs.VendorBill.target_locator!(payload)

    application_id =
      if plan.requested,
        do: plan.requested.allocation_id,
        else: get_in(plan.edge.metadata || %{}, ["allocation_id"]) || plan.edge.source_ref

    authority =
      VendorBillPaymentAuthority.new(
        context,
        root_mutation,
        plan.vendor_bill.id,
        target_locator,
        application_id
      )

    with {:ok, event} <-
           ResourcePropagation.event_context(
             :vendor_bill,
             context,
             payload,
             event_key,
             target_document_id: plan.vendor_bill.id,
             causation_mutation_id: root_mutation.id,
             root_mutation_id: root_mutation.id
           ),
         {:ok, result} <-
           ReactorHelpers.process_with_reactor(
             VendorBillSpec.reactor(),
             %{id: context.tenant_id},
             payload,
             "inbound.vendor_bill",
             actor: actor,
             atomic_companion: authority,
             atomic_companion_evidence: authority.source_evidence,
             command_action: :update_payment_balance,
             default_connection?: false,
             finalize_mutation_group?: false,
             mutation_context: context,
             mutation_event: event,
             quarantine?: false,
             reactor_async?: false,
             semantic_action: :update_payment_balance,
             workflow_tracking?: false
           ) do
      {:ok,
       %{
         bill_id: plan.vendor_bill.id,
         mutation_id: result.mutation_id,
         outcome: result.mutation_outcome,
         version_id: result.document_version_id
       }}
    end
  end

  defp authenticate_edge_child(context, actor, edge, child) do
    metadata =
      (edge.metadata || %{})
      |> Map.put("vendor_bill_mutation_id", child.mutation_id)
      |> Map.put("vendor_bill_version_id", child.version_id)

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
      {:error, reason} -> {:error, {:vendor_credit_application_edge_failed, reason}}
    end
  end

  defp update_edge(edge, metadata, tenant_id, actor) do
    opts =
      [tenant: tenant_id, return_notifications?: true]
      |> maybe_put(:actor, actor)

    case Document.update_document_edge_metadata(edge, %{metadata: metadata}, opts) do
      {:ok, updated, notifications} -> {:ok, updated, notifications}
      {:ok, updated} -> {:ok, updated, []}
      {:error, reason} -> {:error, {:vendor_credit_application_edge_failed, reason}}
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
          else: {:error, :vendor_credit_allocation_amount_invalid}

      :error ->
        {:error, :vendor_credit_allocation_amount_invalid}
    end
  end

  defp edge_amount(value) when value in [nil, ""], do: {:ok, Decimal.new(0)}
  defp edge_amount(value), do: non_negative_decimal(value)

  defp non_negative_decimal(value) do
    case Decimal.cast(value) do
      {:ok, decimal} ->
        if Decimal.compare(decimal, 0) in [:gt, :eq],
          do: {:ok, decimal},
          else: {:error, :vendor_credit_settlement_edge_amount_invalid}

      :error ->
        {:error, :vendor_credit_settlement_edge_amount_invalid}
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

  @doc "Returns the stable server-owned identity for one VendorCredit/VendorBill application."
  def allocation_id(vendor_credit_id, bill_id) do
    digest =
      Digest.component("vendor-credit-application-id", %{
        "vendor_credit_id" => vendor_credit_id,
        "bill_id" => bill_id
      })

    "vendor-credit-application-#{digest}"
  end

  defp normalize_applications(applications) do
    applications
    |> Enum.map(fn application ->
      %{
        "allocated_at" => Map.get(application, "allocated_at"),
        "allocation_id" => Map.get(application, "allocation_id"),
        "amount" => normalized_decimal(Map.get(application, "amount")),
        "bill_id" => normalized_uuid(Map.get(application, "bill_id"))
      }
    end)
    |> Enum.sort_by(&{&1["bill_id"], &1["allocation_id"]})
  end

  defp normalized_decimal(value) do
    case Decimal.cast(value) do
      {:ok, decimal} -> decimal_string(decimal)
      :error -> value
    end
  end

  defp normalized_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> value
    end
  end

  defp maybe_inject_fault(%{fault_stage: stage}, stage),
    do: {:error, {:vendor_credit_application_fault, stage}}

  defp maybe_inject_fault(_companion, _stage), do: :ok

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
