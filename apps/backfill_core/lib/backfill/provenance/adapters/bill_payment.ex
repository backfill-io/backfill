# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.Adapters.BillPayment do
  @moduledoc """
  BillPayment-specific persistence and dependency authentication for the shared writer.

  The adapter persists the bill payment. For authenticated commands,
  `BillPaymentWorkflow` uses `BillPaymentApplication` to update the affected
  vendor bills in the same transaction. Callers authenticate connector,
  matching, and quarantine effects separately.
  """

  import Ecto.Query

  alias Ash.Changeset
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.Procurement

  alias Backfill.Provenance.{
    CanonicalContent,
    Digest,
    NativeDependencyEvidence,
    ResourceWriter
  }

  alias Backfill.Provenance.Codecs.BillPayment, as: BillPaymentCodec
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{Account, BillPayment, Vendor, VendorBill}

  @behaviour Backfill.Provenance.ResourceAdapter

  @document_type "finance.bill_payment"
  @semantic_actions BillPaymentCodec.semantic_actions()

  @persisted_fields ~w(
    subsidiary_id vendor_id bill_id payment_number amount currency payment_date payment_method
    payment_account_id payment_method_type payment_method_details is_1099_eligible form_1099_type approval_status
    status metadata
  )a

  @impl true
  def resource, do: BillPayment

  @impl true
  def document_type, do: @document_type

  @impl true
  def normalize_canonical(canonical), do: canonical

  @impl true
  def locate_document(tenant_id, locator) do
    query =
      BillPayment
      |> where(
        [bill_payment],
        bill_payment.tenant_id == ^tenant_id and
          bill_payment.source_system == ^locator["source_system"] and
          bill_payment.source_id == ^locator["source_id"]
      )
      |> locator_connection(locator["connection_id"])

    case Repo.all(query) do
      [] -> nil
      [bill_payment] -> bill_payment
      _duplicates -> raise ArgumentError, "bill_payment target locator is ambiguous"
    end
  end

  @impl true
  def get_document(tenant_id, document_id) do
    Procurement.get_canonical_bill_payment!(document_id,
      tenant: tenant_id,
      authorize?: false,
      not_found_error?: false
    )
  end

  @impl true
  def prepare_dependencies(tenant, opts) do
    case Keyword.fetch(opts, :provenance_payload) do
      {:ok, payload} -> prepare_dependencies_with_payload(tenant, payload, opts)
      :error -> {:error, :bill_payment_dependency_payload_missing}
    end
  end

  defp prepare_dependencies_with_payload(tenant, payload, opts) do
    semantic_action = Keyword.get(opts, :semantic_action)

    action_type =
      if Keyword.get(opts, :provenance_document_exists?, false), do: :update, else: :create

    hook_opts =
      if semantic_action in @semantic_actions,
        do: [execution_surface: :not_hook_capable],
        else: []

    with {:ok, hook_plan} <-
           NativeDependencyEvidence.attest("BillPayment", action_type, hook_opts),
         {:ok, entity_reads} <- authenticate_entity_reads(tenant.id, payload) do
      {:ok,
       %{
         entity_reads: entity_reads,
         hook_plan: hook_plan,
         input_payload: BillPaymentCodec.normalize_payload(payload),
         tenant_id: tenant.id
       }}
    end
  end

  @impl true
  def effective_dependencies(document, plan) do
    effective_payload =
      plan.input_payload
      |> BillPaymentCodec.normalize_payload()

    hook_execution = plan.hook_plan

    with {:ok, entity_reads} <- authenticate_entity_reads(plan.tenant_id, effective_payload),
         :ok <- validate_effective_entity_refs(document, effective_payload, entity_reads) do
      {:ok, dependencies(hook_execution, entity_reads)}
    end
  end

  @impl true
  def rejected_dependencies(%{entity_reads: entity_reads, hook_plan: hook_plan}, reason) do
    hook_plan
    |> NativeDependencyEvidence.reject(reason)
    |> dependencies(entity_reads)
  end

  @impl true
  def create_document(tenant, _canonical, payload_map, opts) do
    payload_map = persistence_payload(payload_map, opts)
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    attrs =
      @persisted_fields
      |> Map.new(fn field -> {field, persisted_value(payload_map, field)} end)
      |> Map.merge(%{
        tenant_id: tenant.id,
        connection_id: Map.get(payload_map, "connection_id"),
        source_system: Map.get(payload_map, "source_system"),
        source_id: Map.get(payload_map, "source_id")
      })

    ResourceWriter.create_adapter_document(
      BillPayment,
      :ingest,
      attrs,
      ash_opts,
      fn changeset ->
        changeset
        |> Changeset.set_context(%{
          provenance_bill_payment_writer?: true
        })
      end
    )
  end

  @impl true
  def update_document(tenant, document, _canonical, payload_map, opts) do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)
    payload_map = persistence_payload(payload_map, opts)

    changeset =
      document
      |> Changeset.for_update(:update, %{}, ash_opts)
      |> Changeset.set_context(%{
        provenance_bill_payment_writer?: true
      })

    changeset =
      Enum.reduce(@persisted_fields, changeset, fn field, acc ->
        Changeset.force_change_attribute(acc, field, persisted_value(payload_map, field))
      end)

    Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
  end

  @impl true
  def semantic_action(tenant, document, action, _canonical, payload, opts)
      when action in @semantic_actions do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    ash_action = if action == :delete, do: :void, else: action

    changeset =
      document
      |> Changeset.for_update(ash_action, %{}, ash_opts)
      |> Changeset.set_context(%{
        provenance_bill_payment_writer?: true
      })

    changeset =
      if action in [:void, :delete] do
        changeset
        |> Changeset.force_change_attribute(:bill_id, nil)
        |> Changeset.force_change_attribute(:metadata, Map.get(payload, "metadata", %{}))
      else
        changeset
      end

    Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
  end

  def semantic_action(_tenant, _document, :destroy, _canonical, _payload, _opts),
    do: {:error, :bill_payment_physical_destroy_forbidden}

  def semantic_action(_tenant, _document, action, _canonical, _payload, _opts),
    do: {:error, {:bill_payment_semantic_action_not_supported, action}}

  @impl true
  def effective_payload(input_payload, document) do
    persisted = get_document(document.tenant_id, document.id) || document

    input_payload
    |> Map.merge(%{
      "source_id" => persisted.source_id,
      "source_system" => persisted.source_system,
      "connection_id" => persisted.connection_id,
      "subsidiary_id" => persisted.subsidiary_id,
      "vendor_id" => persisted.vendor_id,
      "bill_id" => persisted.bill_id,
      "payment_number" => persisted.payment_number,
      "amount" => persisted.amount,
      "currency" => persisted.currency,
      "payment_date" => persisted.payment_date,
      "payment_method" => persisted.payment_method,
      "payment_account_id" => persisted.payment_account_id,
      "payment_method_type" => persisted.payment_method_type,
      "payment_method_details" => persisted.payment_method_details || %{},
      "is_1099_eligible" => persisted.is_1099_eligible,
      "form_1099_type" => persisted.form_1099_type,
      "approval_status" => atom_string(persisted.approval_status),
      "status" => atom_string(persisted.status),
      "metadata" => persisted.metadata || %{}
    })
    |> BillPaymentCodec.normalize_payload()
  end

  @impl true
  def persist_version(%{document: %{payment_date: payment_date}})
      when not is_struct(payment_date, Date),
      do: {:error, :bill_payment_payment_date_missing}

  def persist_version(%{
        tenant: tenant,
        document: document,
        parent: parent,
        payload: payload_map,
        content_hash: content_hash,
        content_hash_version: content_hash_version,
        mutation_id: mutation_id,
        version_id: version_id,
        semantic_action: semantic_action,
        opts: opts
      }) do
    canonical_for_version = %{
      document_date: document.payment_date,
      effective_date: document.payment_date,
      payment_date: document.payment_date,
      occurred_at: document.payment_date,
      status: document.status,
      currency: document.currency,
      amount: document.amount,
      total_amount: document.amount
    }

    version_opts = [
      payload_map: payload_map,
      canonical: canonical_for_version,
      canonical_content_hash: content_hash,
      canonical_content_hash_version: content_hash_version,
      mutation_id: mutation_id,
      version_id: version_id,
      parent_version_id: parent && parent.id
    ]

    version_opts =
      if semantic_action in [:void, :delete],
        do: Keyword.put(version_opts, :version_type, :tombstone),
        else: version_opts

    version_opts =
      case Keyword.get(opts, :actor) do
        nil -> version_opts
        actor -> Keyword.put(version_opts, :actor, actor)
      end

    Versioning.create_version(document, @document_type, tenant.id, version_opts)
  end

  @impl true
  def persist_lines(_tenant, _document, _version, _canonical, _opts), do: {:ok, []}

  @impl true
  def operation(%{"semantic_action" => "void"}, _base), do: :void
  def operation(%{"semantic_action" => "delete"}, _base), do: :tombstone
  def operation(_command, nil), do: :create
  def operation(_command, _base), do: :replace

  @impl true
  def enqueue_policies(version, tenant_id, opts) do
    Versioning.enqueue_policies(version, tenant_id, opts)
  end

  defp authenticate_entity_reads(tenant_id, payload) do
    payload = BillPaymentCodec.normalize_payload(payload)
    account_ids = authoritative_account_ids(payload)
    bill_refs = bill_references(payload)

    with {:ok, accounts} <- account_reads(tenant_id, account_ids),
         {:ok, vendor} <- vendor_read(tenant_id, payload),
         {:ok, vendor_bills} <- vendor_bill_reads(tenant_id, payload, bill_refs),
         {:ok, fx} <- fx_read(payload) do
      {:ok,
       %{
         "accounts" => accounts,
         "vendor" => vendor,
         "fx" => fx,
         "vendor_bills" => vendor_bills,
         "schema_version" => 1
       }}
    end
  end

  defp authoritative_account_ids(payload) do
    adjustment_ids =
      payload
      |> Map.get("allocations", [])
      |> Enum.flat_map(&Map.get(&1, "operational_adjustments", []))
      |> Enum.map(&Map.get(&1, "account_id"))

    [Map.get(payload, "payment_account_id") | adjustment_ids]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map(fn account_id ->
      case Ecto.UUID.cast(account_id) do
        {:ok, normalized_id} -> normalized_id
        :error -> account_id
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp account_reads(_tenant_id, []), do: {:ok, []}

  defp account_reads(tenant_id, account_ids) do
    if Enum.any?(account_ids, &(Ecto.UUID.cast(&1) == :error)) do
      {:error, :bill_payment_account_id_invalid}
    else
      accounts =
        Account
        |> where([account], account.tenant_id == ^tenant_id and account.id in ^account_ids)
        |> order_by([account], asc: account.id)
        |> lock("FOR SHARE")
        |> Repo.all()

      if Enum.map(accounts, &to_string(&1.id)) == account_ids do
        {:ok, Enum.map(accounts, &entity_read(&1, "account"))}
      else
        {:error, :bill_payment_account_dependency_invalid}
      end
    end
  end

  defp vendor_read(tenant_id, payload) do
    reference = Map.get(payload, "vendor_id")

    if reference in [nil, ""] do
      {:error, :bill_payment_vendor_dependency_missing}
    else
      Vendor
      |> dependency_query(tenant_id, payload, reference)
      |> lock("FOR SHARE")
      |> Repo.all()
      |> case do
        [vendor] -> {:ok, entity_read(vendor, "vendor", reference)}
        [] -> {:error, :bill_payment_vendor_dependency_missing}
        _duplicates -> {:error, :bill_payment_vendor_dependency_ambiguous}
      end
    end
  end

  defp vendor_bill_reads(_tenant_id, _payload, []), do: {:ok, []}

  defp vendor_bill_reads(tenant_id, payload, references) do
    references
    |> Enum.reduce_while({:ok, []}, fn reference, {:ok, reads} ->
      case vendor_bill_read(tenant_id, payload, reference) do
        {:ok, read} -> {:cont, {:ok, [read | reads]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, reads} -> {:ok, Enum.sort_by(reads, & &1["id"])}
      {:error, reason} -> {:error, reason}
    end
  end

  defp vendor_bill_read(tenant_id, payload, reference) do
    vendor_bills =
      VendorBill
      |> dependency_query(tenant_id, payload, reference)
      |> lock("FOR SHARE")
      |> Repo.all()

    case vendor_bills do
      [vendor_bill] ->
        case vendor_bill_head(tenant_id, vendor_bill.id) do
          {:ok, head} ->
            {:ok,
             vendor_bill
             |> entity_read("vendor_bill", reference)
             |> Map.merge(%{
               "content_hash" =>
                 head.canonical_content_hash ||
                   CanonicalContent.hash(head.document_type, head.payload),
               "document_type" => head.document_type,
               "version_id" => head.id
             })}

          {:error, reason} ->
            {:error, reason}
        end

      [] ->
        {:error, :bill_payment_vendor_bill_dependency_missing}

      _duplicates ->
        {:error, :bill_payment_vendor_bill_dependency_ambiguous}
    end
  end

  defp vendor_bill_head(tenant_id, vendor_bill_id) do
    CanonicalVersion
    |> where(
      [version],
      version.tenant_id == ^tenant_id and version.document_id == ^vendor_bill_id and
        version.latest == true and version.document_type in ["vendor_bill", "finance.vendor_bill"]
    )
    |> lock("FOR SHARE")
    |> Repo.all()
    |> case do
      [head] -> {:ok, head}
      [] -> {:error, :bill_payment_vendor_bill_head_missing}
      _duplicates -> {:error, :bill_payment_vendor_bill_head_ambiguous}
    end
  end

  defp dependency_query(resource, tenant_id, payload, reference)
       when is_binary(reference) do
    if Ecto.UUID.cast(reference) != :error do
      where(resource, [entity], entity.tenant_id == ^tenant_id and entity.id == ^reference)
    else
      source_system = Map.get(payload, "source_system")

      resource
      |> where(
        [entity],
        entity.tenant_id == ^tenant_id and entity.source_system == ^source_system and
          entity.source_id == ^reference
      )
      |> dependency_connection(Map.get(payload, "connection_id"))
    end
  end

  defp dependency_query(_resource, _tenant_id, _payload, _reference),
    do: raise(ArgumentError, "bill_payment dependency reference is invalid")

  defp bill_references(payload) do
    allocation_refs =
      payload
      |> Map.get("allocations", [])
      |> Enum.map(&Map.get(&1, "bill_id"))

    [Map.get(payload, "bill_id") | allocation_refs]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp fx_read(payload) do
    payload
    |> Map.get("allocations", [])
    |> Enum.reduce_while({:ok, []}, fn allocation, {:ok, reads} ->
      case fx_allocation_read(allocation, payload) do
        {:ok, nil} ->
          {:cont, {:ok, reads}}

        {:ok, read} ->
          {:cont, {:ok, [read | reads]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, []} -> {:ok, nil}
      {:ok, reads} -> {:ok, %{"allocations" => Enum.sort_by(reads, & &1["allocation_id"])}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fx_allocation_read(allocation, payload) do
    document_currency = Map.get(allocation, "document_currency") || Map.get(payload, "currency")

    settlement_currency =
      Map.get(allocation, "settlement_currency") || Map.get(payload, "currency")

    historical_rate = Map.get(allocation, "historical_rate")

    cond do
      document_currency != settlement_currency and historical_rate in [nil, ""] ->
        {:error, :bill_payment_fx_dependency_missing}

      historical_rate in [nil, ""] ->
        {:ok, nil}

      true ->
        fx_rate_read(allocation, document_currency, settlement_currency, historical_rate)
    end
  end

  defp fx_rate_read(allocation, document_currency, settlement_currency, historical_rate) do
    case Decimal.cast(historical_rate) do
      {:ok, rate} ->
        if Decimal.positive?(rate) do
          {:ok,
           %{
             "allocation_id" => Map.get(allocation, "allocation_id"),
             "authority" => "accepted_input",
             "document_currency" => document_currency,
             "historical_rate" => decimal_string(rate),
             "historical_rate_date" => Map.get(allocation, "historical_rate_date"),
             "settlement_currency" => settlement_currency
           }}
        else
          {:error, :bill_payment_fx_dependency_invalid}
        end

      :error ->
        {:error, :bill_payment_fx_dependency_invalid}
    end
  end

  defp validate_effective_entity_refs(document, payload, entity_reads) do
    vendor = entity_reads["vendor"]
    account_ids = MapSet.new(entity_reads["accounts"], & &1["id"])
    bill_refs = MapSet.new(entity_reads["vendor_bills"], & &1["reference"])
    bill_ids = MapSet.new(entity_reads["vendor_bills"], & &1["id"])

    cond do
      not vendor_ref_authenticated?(document.vendor_id, vendor) ->
        {:error, :bill_payment_vendor_dependency_changed}

      not bill_ref_authenticated?(document.bill_id, bill_refs, bill_ids) ->
        {:error, :bill_payment_vendor_bill_dependency_changed}

      not Enum.all?(authoritative_account_ids(payload), &MapSet.member?(account_ids, &1)) ->
        {:error, :bill_payment_account_dependency_changed}

      not Enum.all?(bill_references(payload), &bill_ref_authenticated?(&1, bill_refs, bill_ids)) ->
        {:error, :bill_payment_vendor_bill_dependency_changed}

      true ->
        :ok
    end
  end

  defp vendor_ref_authenticated?(vendor_id, %{"id" => authenticated_id}),
    do: to_string(vendor_id) == authenticated_id

  defp vendor_ref_authenticated?(_vendor_id, _read), do: false

  defp bill_ref_authenticated?(nil, _bill_refs, _bill_ids), do: true

  defp bill_ref_authenticated?(bill_id, bill_refs, bill_ids) do
    reference = to_string(bill_id)
    MapSet.member?(bill_refs, reference) or MapSet.member?(bill_ids, reference)
  end

  defp dependencies(hook_execution, entity_reads) do
    %{
      "hook_execution" => hook_execution,
      "entity_reads" => entity_reads,
      "dependency_digest" =>
        Digest.component("bill-payment-dependencies", %{
          "entity_reads" => entity_reads,
          "hook_execution" => hook_execution
        })
    }
  end

  defp persistence_payload(payload_map, opts) do
    dependencies = Keyword.fetch!(opts, :authenticated_dependency_context)
    vendor = dependencies.entity_reads["vendor"]
    vendor_bills = dependencies.entity_reads["vendor_bills"]
    normalized = BillPaymentCodec.normalize_payload(payload_map)

    payment_date =
      Map.get(normalized, "payment_date") ||
        opts |> Keyword.fetch!(:accepted_at) |> DateTime.to_date()

    bill_ids =
      Enum.reduce(vendor_bills, %{}, fn read, acc ->
        acc
        |> Map.put(read["reference"], read["id"])
        |> Map.put(read["id"], read["id"])
      end)

    normalized
    |> Map.put("payment_date", payment_date)
    |> Map.put("vendor_id", vendor["id"])
    |> Map.update("bill_id", nil, &Map.get(bill_ids, &1, &1))
    |> Map.update("allocations", [], fn allocations ->
      Enum.map(allocations, fn allocation ->
        Map.update(allocation, "bill_id", nil, &Map.get(bill_ids, &1, &1))
      end)
    end)
  end

  defp entity_read(entity, type, reference \\ nil) do
    %{
      "connection_id" => entity.connection_id && to_string(entity.connection_id),
      "entity" => type,
      "id" => to_string(entity.id),
      "reference" => reference,
      "source_id" => entity.source_id,
      "source_system" => entity.source_system,
      "tenant_id" => to_string(entity.tenant_id)
    }
  end

  defp locator_connection(query, nil),
    do: where(query, [bill_payment], is_nil(bill_payment.connection_id))

  defp locator_connection(query, connection_id),
    do: where(query, [bill_payment], bill_payment.connection_id == ^connection_id)

  defp dependency_connection(query, nil), do: where(query, [entity], is_nil(entity.connection_id))

  defp dependency_connection(query, connection_id),
    do: where(query, [entity], entity.connection_id == ^connection_id)

  defp ash_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp ash_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  defp persisted_value(payload, :amount), do: decimal(Map.get(payload, "amount"))
  defp persisted_value(payload, :payment_date), do: Map.get(payload, "payment_date")

  defp persisted_value(payload, field) when field in [:approval_status, :status] do
    case Map.get(payload, Atom.to_string(field)) do
      value when is_binary(value) -> String.to_existing_atom(value)
      value -> value
    end
  end

  defp persisted_value(payload, field), do: Map.get(payload, Atom.to_string(field))

  defp decimal(value) do
    case Decimal.cast(value) do
      {:ok, decimal} -> decimal
      :error -> value
    end
  end

  defp decimal_string(value) do
    value
    |> decimal()
    |> Decimal.normalize()
    |> Decimal.to_string(:normal)
  end

  defp atom_string(nil), do: nil
  defp atom_string(value) when is_atom(value), do: Atom.to_string(value)
  defp atom_string(value), do: value
end
