# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.Adapters.Payment do
  @moduledoc """
  Payment-specific persistence and dependency authentication for the shared writer.

  The adapter persists the payment. For authenticated commands that apply or
  reverse invoice payments, `PaymentWorkflow` uses `PaymentApplication` to
  update the affected invoices in the same transaction. Callers authenticate
  connector, matching, and payout effects separately.
  """

  import Ecto.Query

  alias Ash.Changeset
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.Finance

  alias Backfill.Provenance.{
    CanonicalContent,
    Digest,
    NativeDependencyEvidence
  }

  alias Backfill.Provenance.Codecs.Payment, as: PaymentCodec
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{Account, Customer, Invoice, Payment}

  @behaviour Backfill.Provenance.ResourceAdapter

  @document_type "finance.payment"
  @semantic_actions PaymentCodec.semantic_actions()

  @persisted_fields ~w(
    subsidiary_id amount currency status customer_id invoice_id payment_method payment_method_type
    payment_method_details occurred_at settlement_payout_id balance_transaction_id fee_amount
    net_amount tax_amount fee_details source_metadata deposit_account_id source_currency
    settlement_currency exchange_rate metadata
  )a

  @impl true
  def resource, do: Payment

  @impl true
  def document_type, do: @document_type

  @impl true
  def normalize_canonical(canonical), do: canonical

  @impl true
  def locate_document(tenant_id, locator) do
    query =
      Payment
      |> where(
        [payment],
        payment.tenant_id == ^tenant_id and
          payment.source_system == ^locator["source_system"] and
          payment.source_id == ^locator["source_id"]
      )
      |> locator_connection(locator["connection_id"])

    case Repo.all(query) do
      [] -> nil
      [payment] -> payment
      _duplicates -> raise ArgumentError, "payment target locator is ambiguous"
    end
  end

  @impl true
  def get_document(tenant_id, document_id) do
    Finance.get_canonical_payment!(document_id,
      tenant: tenant_id,
      authorize?: false,
      not_found_error?: false
    )
  end

  @impl true
  def prepare_dependencies(tenant, opts) do
    case Keyword.fetch(opts, :provenance_payload) do
      {:ok, payload} -> prepare_dependencies_with_payload(tenant, payload, opts)
      :error -> {:error, :payment_dependency_payload_missing}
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
           NativeDependencyEvidence.attest("Payment", action_type, hook_opts),
         {:ok, entity_reads} <- authenticate_entity_reads(tenant.id, payload) do
      {:ok, %{entity_reads: entity_reads, hook_plan: hook_plan}}
    end
  end

  @impl true
  def effective_dependencies(document, %{entity_reads: entity_reads, hook_plan: hook_plan}) do
    hook_execution = hook_plan

    with :ok <- validate_effective_entity_refs(document, entity_reads) do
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
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)
    payload_map = persistence_payload(payload_map, opts)
    args = %{tenant_id: tenant.id, canonical: payload_map}

    Payment
    |> Changeset.new()
    |> Changeset.set_arguments(args)
    |> Changeset.for_create(:ingest, %{}, ash_opts)
    |> Changeset.set_context(%{provenance_payment_writer?: true})
    |> Ash.create(Keyword.put(ash_opts, :return_notifications?, true))
  end

  @impl true
  def update_document(tenant, document, _canonical, payload_map, opts) do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)
    payload_map = persistence_payload(payload_map, opts)

    changeset =
      document
      |> Changeset.for_update(:update, %{}, ash_opts)
      |> Changeset.set_context(%{provenance_payment_writer?: true})

    changeset =
      Enum.reduce(@persisted_fields, changeset, fn field, acc ->
        value =
          case field do
            :deposit_account_id -> Map.get(payload_map, "deposit_to_account_id")
            _field -> Map.get(payload_map, Atom.to_string(field))
          end

        Changeset.force_change_attribute(acc, field, value)
      end)

    Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
  end

  @impl true
  def semantic_action(tenant, document, action, _canonical, payload, opts)
      when action in @semantic_actions do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    attrs =
      case action do
        :link_to_payout ->
          %{settlement_payout_id: Map.get(payload, "settlement_payout_id")}

        :delete ->
          %{}

        _status_action ->
          %{}
      end

    ash_action = if action == :delete, do: :void, else: action

    changeset =
      document
      |> Changeset.for_update(ash_action, attrs, ash_opts)
      |> Changeset.set_context(%{provenance_payment_writer?: true})

    changeset =
      if action in [:void, :delete] do
        changeset
        |> Changeset.force_change_attribute(:invoice_id, nil)
        |> Changeset.force_change_attribute(:metadata, Map.get(payload, "metadata", %{}))
      else
        changeset
      end

    Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
  end

  def semantic_action(_tenant, _document, :destroy, _canonical, _payload, _opts),
    do: {:error, :payment_physical_destroy_forbidden}

  def semantic_action(_tenant, _document, action, _canonical, _payload, _opts),
    do: {:error, {:payment_semantic_action_not_supported, action}}

  @impl true
  def effective_payload(input_payload, document) do
    persisted = get_document(document.tenant_id, document.id) || document

    input_payload
    |> Map.merge(%{
      "source_id" => persisted.source_id,
      "source_system" => persisted.source_system,
      "connection_id" => persisted.connection_id,
      "subsidiary_id" => persisted.subsidiary_id,
      "amount" => persisted.amount,
      "currency" => persisted.currency,
      "status" => atom_string(persisted.status),
      "customer_id" => persisted.customer_id,
      "invoice_id" => persisted.invoice_id,
      "payment_method" => persisted.payment_method,
      "payment_method_type" => persisted.payment_method_type,
      "payment_method_details" => persisted.payment_method_details || %{},
      "occurred_at" => persisted.occurred_at,
      "settlement_payout_id" => persisted.settlement_payout_id,
      "balance_transaction_id" => persisted.balance_transaction_id,
      "fee_amount" => persisted.fee_amount,
      "net_amount" => persisted.net_amount,
      "tax_amount" => persisted.tax_amount,
      "fee_details" => persisted.fee_details || [],
      "source_metadata" => persisted.source_metadata || %{},
      "deposit_to_account_id" => persisted.deposit_account_id,
      "source_currency" => persisted.source_currency,
      "settlement_currency" => persisted.settlement_currency,
      "exchange_rate" => persisted.exchange_rate,
      "metadata" => persisted.metadata || %{}
    })
    |> PaymentCodec.normalize_payload()
  end

  @impl true
  def persist_version(%{document: %{occurred_at: occurred_at}})
      when not is_struct(occurred_at, DateTime),
      do: {:error, :payment_occurred_at_missing}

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
      document_date: DateTime.to_date(document.occurred_at),
      effective_date: DateTime.to_date(document.occurred_at),
      occurred_at: document.occurred_at,
      recorded_at: document.occurred_at,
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
      case semantic_action do
        action when action in [:void, :delete] ->
          Keyword.put(version_opts, :version_type, :tombstone)

        :link_to_payout ->
          Keyword.put(version_opts, :version_type, :correction)

        _other ->
          version_opts
      end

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
  def operation(%{"semantic_action" => "complete"}, _base), do: :patch
  def operation(%{"semantic_action" => "link_to_payout"}, _base), do: :correct
  def operation(_command, nil), do: :create
  def operation(_command, _base), do: :replace

  @impl true
  def enqueue_policies(version, tenant_id, opts) do
    Versioning.enqueue_policies(version, tenant_id, opts)
  end

  defp authenticate_entity_reads(tenant_id, payload) do
    payload = PaymentCodec.normalize_payload(payload)
    account_ids = authoritative_account_ids(payload)
    invoice_refs = invoice_references(payload)

    with {:ok, accounts} <- account_reads(tenant_id, account_ids),
         {:ok, customer} <- customer_read(tenant_id, payload),
         {:ok, invoices} <- invoice_reads(tenant_id, payload, invoice_refs),
         {:ok, fx} <- fx_read(payload) do
      {:ok,
       %{
         "accounts" => accounts,
         "customer" => customer,
         "fx" => fx,
         "invoices" => invoices,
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

    [Map.get(payload, "deposit_to_account_id") | adjustment_ids]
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
      {:error, :payment_account_id_invalid}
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
        {:error, :payment_account_dependency_invalid}
      end
    end
  end

  defp customer_read(tenant_id, payload) do
    reference = Map.get(payload, "customer_id")

    if reference in [nil, ""] do
      {:ok, nil}
    else
      Customer
      |> dependency_query(tenant_id, payload, reference)
      |> lock("FOR SHARE")
      |> Repo.all()
      |> case do
        [customer] -> {:ok, entity_read(customer, "customer", reference)}
        [] -> {:error, :payment_customer_dependency_missing}
        _duplicates -> {:error, :payment_customer_dependency_ambiguous}
      end
    end
  end

  defp invoice_reads(_tenant_id, _payload, []), do: {:ok, []}

  defp invoice_reads(tenant_id, payload, references) do
    references
    |> Enum.reduce_while({:ok, []}, fn reference, {:ok, reads} ->
      case invoice_read(tenant_id, payload, reference) do
        {:ok, read} -> {:cont, {:ok, [read | reads]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, reads} -> {:ok, Enum.sort_by(reads, & &1["id"])}
      {:error, reason} -> {:error, reason}
    end
  end

  defp invoice_read(tenant_id, payload, reference) do
    invoices =
      Invoice
      |> dependency_query(tenant_id, payload, reference)
      |> lock("FOR SHARE")
      |> Repo.all()

    case invoices do
      [invoice] ->
        case invoice_head(tenant_id, invoice.id) do
          {:ok, head} ->
            {:ok,
             invoice
             |> entity_read("invoice", reference)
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
        {:error, :payment_invoice_dependency_missing}

      _duplicates ->
        {:error, :payment_invoice_dependency_ambiguous}
    end
  end

  defp invoice_head(tenant_id, invoice_id) do
    CanonicalVersion
    |> where(
      [version],
      version.tenant_id == ^tenant_id and version.document_id == ^invoice_id and
        version.latest == true and version.document_type in ["invoice", "finance.invoice"]
    )
    |> lock("FOR SHARE")
    |> Repo.all()
    |> case do
      [head] -> {:ok, head}
      [] -> {:error, :payment_invoice_head_missing}
      _duplicates -> {:error, :payment_invoice_head_ambiguous}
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
    do: raise(ArgumentError, "payment dependency reference is invalid")

  @doc "Resolve invoice targets for ordered settlement locking before dependency authentication."
  def invoice_dependency_ids(tenant_id, payload) do
    Enum.flat_map(invoice_references(payload), fn reference ->
      case Ecto.UUID.cast(reference) do
        {:ok, id} ->
          [id]

        :error ->
          Invoice
          |> dependency_query(tenant_id, payload, reference)
          |> select([invoice], invoice.id)
          |> Repo.all()
      end
    end)
  end

  defp invoice_references(payload) do
    allocation_refs =
      payload
      |> Map.get("allocations", [])
      |> Enum.map(&Map.get(&1, "invoice_id"))

    [Map.get(payload, "invoice_id") | allocation_refs]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp fx_read(payload) do
    source_currency = Map.get(payload, "source_currency") || Map.get(payload, "currency")
    settlement_currency = Map.get(payload, "settlement_currency") || Map.get(payload, "currency")
    rate = Map.get(payload, "exchange_rate")

    cond do
      source_currency != settlement_currency and rate in [nil, ""] ->
        {:error, :payment_fx_dependency_missing}

      rate in [nil, ""] ->
        {:ok, nil}

      true ->
        accepted_fx_read(rate, source_currency, settlement_currency)
    end
  end

  defp accepted_fx_read(rate, source_currency, settlement_currency) do
    with {:ok, decimal} <- Decimal.cast(rate),
         :gt <- Decimal.compare(decimal, 0) do
      {:ok,
       %{
         "authority" => "accepted_input",
         "exchange_rate" =>
           decimal
           |> Decimal.normalize()
           |> Decimal.to_string(:normal),
         "settlement_currency" => settlement_currency,
         "source_currency" => source_currency
       }}
    else
      _invalid -> {:error, :payment_fx_dependency_invalid}
    end
  end

  defp validate_effective_entity_refs(document, entity_reads) do
    customer = entity_reads["customer"]
    account_ids = MapSet.new(entity_reads["accounts"], & &1["id"])
    invoice_refs = MapSet.new(entity_reads["invoices"], & &1["reference"])
    invoice_ids = MapSet.new(entity_reads["invoices"], & &1["id"])

    cond do
      not customer_ref_authenticated?(document.customer_id, customer) ->
        {:error, :payment_customer_dependency_changed}

      not account_ref_authenticated?(document.deposit_account_id, account_ids) ->
        {:error, :payment_account_dependency_changed}

      not invoice_ref_authenticated?(document.invoice_id, invoice_refs, invoice_ids) ->
        {:error, :payment_invoice_dependency_changed}

      true ->
        :ok
    end
  end

  defp customer_ref_authenticated?(nil, nil), do: true

  defp customer_ref_authenticated?(customer_id, %{"id" => authenticated_id}),
    do: to_string(customer_id) == authenticated_id

  defp customer_ref_authenticated?(_customer_id, _read), do: false

  defp account_ref_authenticated?(nil, _account_ids), do: true

  defp account_ref_authenticated?(account_id, account_ids),
    do: MapSet.member?(account_ids, to_string(account_id))

  defp invoice_ref_authenticated?(nil, _invoice_refs, _invoice_ids), do: true

  defp invoice_ref_authenticated?(invoice_id, invoice_refs, invoice_ids) do
    reference = to_string(invoice_id)
    MapSet.member?(invoice_refs, reference) or MapSet.member?(invoice_ids, reference)
  end

  defp dependencies(hook_execution, entity_reads) do
    %{
      "hook_execution" => hook_execution,
      "entity_reads" => entity_reads,
      "dependency_digest" =>
        Digest.component("payment-dependencies", %{
          "entity_reads" => entity_reads,
          "hook_execution" => hook_execution
        })
    }
  end

  defp persistence_payload(payload_map, opts) do
    dependencies = Keyword.fetch!(opts, :authenticated_dependency_context)
    customer = dependencies.entity_reads["customer"]
    normalized = PaymentCodec.normalize_payload(payload_map)

    normalized
    |> Map.put(
      "occurred_at",
      Map.get(normalized, "occurred_at") || Keyword.fetch!(opts, :accepted_at)
    )
    |> then(fn payload ->
      if customer, do: Map.put(payload, "customer_id", customer["id"]), else: payload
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

  defp locator_connection(query, nil), do: where(query, [payment], is_nil(payment.connection_id))

  defp locator_connection(query, connection_id),
    do: where(query, [payment], payment.connection_id == ^connection_id)

  defp dependency_connection(query, nil), do: where(query, [entity], is_nil(entity.connection_id))

  defp dependency_connection(query, connection_id),
    do: where(query, [entity], entity.connection_id == ^connection_id)

  defp ash_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp ash_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  defp atom_string(nil), do: nil
  defp atom_string(value) when is_atom(value), do: Atom.to_string(value)
  defp atom_string(value), do: value
end
