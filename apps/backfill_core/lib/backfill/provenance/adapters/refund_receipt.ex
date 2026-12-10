# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.Adapters.RefundReceipt do
  @moduledoc """
  RefundReceipt persistence and dependency authentication for the shared writer.

  Customer and GL account references are resolved under tenant-scoped locks
  before hooks run, then re-authenticated from the effective hook output.
  """

  import Ecto.Query

  alias Ash.Changeset
  alias Backfill.Addresses.Snapshot
  alias Backfill.Documents.{LinesPersistence, Versioning}
  alias Backfill.Domains.Procurement
  alias Backfill.Platform.EntitySerializer
  alias Backfill.Provenance.Codecs.RefundReceipt, as: RefundReceiptCodec

  alias Backfill.Provenance.{
    Digest,
    InvoiceLineIdentity,
    NativeDependencyEvidence
  }

  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, Customer, RefundReceipt}

  @behaviour Backfill.Provenance.ResourceAdapter

  @document_type "finance.refund_receipt"
  @semantic_actions RefundReceiptCodec.semantic_actions()

  @persisted_fields ~w(
    document_number subsidiary_id customer_id payment_id charge_id status reason currency
    total_amount subtotal tax_amount discount_amount document_date effective_date refund_date
    balance_transaction_id fee_amount net_amount fee_details source_currency settlement_currency
    exchange_rate source_metadata metadata billing_address shipping_address billing_state
    billing_country_code
  )a
  @monetary_fields ~w(
    total_amount subtotal tax_amount discount_amount fee_amount net_amount
  )a

  @impl true
  def resource, do: RefundReceipt

  @impl true
  def document_type, do: @document_type

  @impl true
  def normalize_canonical(%{line_items: line_items} = canonical) do
    %{canonical | line_items: Enum.map(line_items, &normalize_line_key/1)}
  end

  def normalize_canonical(canonical), do: canonical

  @impl true
  def locate_document(tenant_id, locator) do
    query =
      RefundReceipt
      |> where(
        [receipt],
        receipt.tenant_id == ^tenant_id and
          receipt.source_system == ^locator["source_system"] and
          receipt.source_id == ^locator["source_id"]
      )
      |> locator_connection(locator["connection_id"])

    case Repo.all(query) do
      [] -> nil
      [receipt] -> receipt
      _duplicates -> raise ArgumentError, "refund_receipt target locator is ambiguous"
    end
  end

  @impl true
  def get_document(tenant_id, document_id) do
    Procurement.get_canonical_refund_receipt!(document_id,
      tenant: tenant_id,
      authorize?: false,
      not_found_error?: false
    )
  end

  @impl true
  def prepare_dependencies(tenant, opts) do
    with {:ok, payload} <- Keyword.fetch(opts, :provenance_payload),
         payload = RefundReceiptCodec.normalize_payload(payload),
         {:ok, hook_plan} <- prepare_native_attestation(opts),
         {:ok, customer} <- customer_read(tenant.id, payload),
         {:ok, accounts} <- account_reads(tenant.id, payload) do
      {:ok,
       %{
         accounts: accounts,
         customer: customer,
         hook_plan: hook_plan,
         input_payload: payload,
         tenant_id: tenant.id
       }}
    else
      :error -> {:error, :refund_receipt_dependency_payload_missing}
      {:error, _reason} = error -> error
    end
  end

  @impl true
  def effective_dependencies(document, plan) do
    effective_payload =
      plan.input_payload
      |> RefundReceiptCodec.normalize_payload()

    hook_execution = plan.hook_plan

    with {:ok, accounts} <- account_reads(plan.tenant_id, effective_payload),
         {:ok, customer} <- effective_customer_read(plan.tenant_id, document, plan.customer),
         :ok <- validate_effective_accounts(effective_payload, accounts) do
      entity_reads = %{
        "accounts" => accounts,
        "customer" => customer,
        "schema_version" => 1
      }

      dependencies = %{
        "entity_reads" => entity_reads,
        "hook_execution" => hook_execution
      }

      {:ok,
       Map.put(
         dependencies,
         "dependency_digest",
         Digest.component("refund-receipt-dependencies", dependencies)
       )}
    end
  end

  @impl true
  def rejected_dependencies(plan, reason) do
    dependencies = %{
      "entity_reads" => %{
        "accounts" => plan.accounts,
        "customer" => plan.customer && Map.drop(plan.customer, ["address_snapshot"]),
        "schema_version" => 1
      },
      "hook_execution" => NativeDependencyEvidence.reject(plan.hook_plan, reason)
    }

    Map.put(
      dependencies,
      "dependency_digest",
      Digest.component("refund-receipt-dependencies", dependencies)
    )
  end

  @impl true
  def create_document(tenant, _canonical, payload_map, opts) do
    payload_map = persistence_payload(payload_map, opts)
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    attrs =
      @persisted_fields
      |> Map.new(&{&1, Map.get(payload_map, Atom.to_string(&1))})
      |> preserve_currency_scale()
      |> Map.merge(%{
        tenant_id: tenant.id,
        connection_id: Map.get(payload_map, "connection_id"),
        source_system: Map.get(payload_map, "source_system"),
        source_id: Map.get(payload_map, "source_id")
      })

    changeset =
      RefundReceipt
      |> Changeset.for_create(:ingest, attrs, ash_opts)
      |> Changeset.set_context(%{
        provenance_refund_receipt_writer?: true
      })

    Ash.create(changeset, Keyword.put(ash_opts, :return_notifications?, true))
  end

  @impl true
  def update_document(tenant, document, _canonical, payload_map, opts) do
    payload_map = persistence_payload(payload_map, opts)
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    attrs =
      @persisted_fields
      |> Map.new(&{&1, Map.get(payload_map, Atom.to_string(&1))})
      |> preserve_currency_scale()

    changeset =
      document
      |> Changeset.for_update(:update, attrs, ash_opts)
      |> Changeset.set_context(%{
        provenance_refund_receipt_writer?: true
      })

    Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
  end

  @impl true
  def semantic_action(tenant, document, action, _canonical, _payload, opts)
      when action in @semantic_actions do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    {ash_action, attrs} =
      case action do
        :complete -> {:transition_status, %{status: :succeeded}}
        :void -> {:void, %{}}
        :delete -> {:void, %{}}
      end

    action_context = %{
      provenance_refund_receipt_writer?: true
    }

    document
    |> Changeset.for_update(
      ash_action,
      attrs,
      Keyword.put(ash_opts, :context, action_context)
    )
    |> Changeset.set_context(action_context)
    |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true))
  end

  def semantic_action(_tenant, _document, :destroy, _canonical, _payload, _opts),
    do: {:error, :refund_receipt_physical_destroy_forbidden}

  def semantic_action(_tenant, _document, action, _canonical, _payload, _opts),
    do: {:error, {:refund_receipt_semantic_action_not_supported, action}}

  @impl true
  def effective_payload(input_payload, document) do
    persisted = get_document(document.tenant_id, document.id) || document

    input_payload
    |> Map.merge(%{
      "source_id" => persisted.source_id,
      "source_system" => persisted.source_system,
      "connection_id" => persisted.connection_id,
      "document_number" => persisted.document_number,
      "subsidiary_id" => persisted.subsidiary_id,
      "customer_id" => persisted.customer_id,
      "payment_id" => persisted.payment_id,
      "charge_id" => persisted.charge_id,
      "status" => atom_string(persisted.status),
      "reason" => persisted.reason,
      "currency" => persisted.currency,
      "total_amount" => persisted.total_amount,
      "subtotal" => persisted.subtotal,
      "tax_amount" => persisted.tax_amount,
      "discount_amount" => persisted.discount_amount,
      "document_date" => persisted.document_date,
      "effective_date" => persisted.effective_date,
      "refund_date" => persisted.refund_date,
      "balance_transaction_id" => persisted.balance_transaction_id,
      "fee_amount" => persisted.fee_amount,
      "net_amount" => persisted.net_amount,
      "fee_details" => persisted.fee_details || [],
      "source_currency" => persisted.source_currency,
      "settlement_currency" => persisted.settlement_currency,
      "exchange_rate" => persisted.exchange_rate,
      "source_metadata" => persisted.source_metadata || %{},
      "metadata" => persisted.metadata || %{},
      "billing_address" => persisted.billing_address,
      "shipping_address" => persisted.shipping_address,
      "billing_state" => persisted.billing_state,
      "billing_country_code" => persisted.billing_country_code
    })
    |> RefundReceiptCodec.normalize_payload()
  end

  @impl true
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
      document_date: document.document_date,
      effective_date: document.effective_date,
      occurred_at: document.refund_date,
      refund_date: document.refund_date,
      status: document.status,
      currency: document.currency,
      total_amount: document.total_amount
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
  def persist_lines(tenant, document, version, canonical, opts) do
    lines =
      canonical.line_items
      |> Enum.map(&EntitySerializer.to_map/1)
      |> Enum.map(&normalize_line_key/1)

    line_opts =
      case Keyword.get(opts, :actor) do
        nil -> [authorize?: false]
        actor -> [authorize?: false, actor: actor]
      end

    LinesPersistence.persist_lines(tenant.id, document.id, version.id, lines, line_opts)
  end

  @impl true
  def operation(%{"semantic_action" => "complete"}, _base), do: :patch
  def operation(%{"semantic_action" => "void"}, _base), do: :void
  def operation(%{"semantic_action" => "delete"}, _base), do: :tombstone
  def operation(_command, nil), do: :create
  def operation(_command, _base), do: :replace

  @impl true
  def enqueue_policies(version, tenant_id, opts) do
    Versioning.enqueue_policies(version, tenant_id, opts)
  end

  defp prepare_native_attestation(opts) do
    action_type =
      if Keyword.get(opts, :provenance_document_exists?, false), do: :update, else: :create

    hook_opts =
      if Keyword.get(opts, :semantic_action) in @semantic_actions,
        do: [execution_surface: :not_hook_capable],
        else: []

    NativeDependencyEvidence.attest("RefundReceipt", action_type, hook_opts)
  end

  defp customer_read(_tenant_id, %{"customer_id" => reference}) when reference in [nil, ""],
    do: {:ok, nil}

  defp customer_read(tenant_id, payload) do
    reference = Map.get(payload, "customer_id")

    if reference in [nil, ""] do
      {:ok, nil}
    else
      query =
        if Ecto.UUID.cast(reference) != :error do
          where(
            Customer,
            [customer],
            customer.tenant_id == ^tenant_id and customer.id == ^reference
          )
        else
          source_system = Map.get(payload, "source_system")

          Customer
          |> where(
            [customer],
            customer.tenant_id == ^tenant_id and
              customer.source_system == ^source_system and
              customer.source_id == ^reference
          )
          |> dependency_connection(Map.get(payload, "connection_id"))
        end

      query
      |> lock("FOR SHARE")
      |> Repo.all()
      |> case do
        [customer] ->
          snapshot = Snapshot.attrs_for(tenant_id, "customer", customer.id)

          {:ok,
           customer |> entity_read("customer", reference) |> Map.put("address_snapshot", snapshot)}

        [] ->
          {:error, :refund_receipt_customer_dependency_missing}

        _duplicates ->
          {:error, :refund_receipt_customer_dependency_ambiguous}
      end
    end
  end

  defp effective_customer_read(_tenant_id, %{customer_id: nil}, nil), do: {:ok, nil}

  defp effective_customer_read(_tenant_id, %{customer_id: nil}, _prepared),
    do: {:error, :refund_receipt_customer_dependency_changed}

  defp effective_customer_read(tenant_id, %{customer_id: customer_id}, prepared) do
    if is_nil(prepared) or prepared["id"] != to_string(customer_id) do
      {:error, :refund_receipt_customer_dependency_changed}
    else
      Customer
      |> where(
        [customer],
        customer.tenant_id == ^tenant_id and customer.id == ^customer_id
      )
      |> lock("FOR SHARE")
      |> Repo.all()
      |> case do
        [customer] ->
          {:ok,
           customer
           |> entity_read("customer", prepared["reference"])
           |> Map.put("address_snapshot", prepared["address_snapshot"] || %{})}

        [] ->
          {:error, :refund_receipt_customer_dependency_changed}

        _duplicates ->
          {:error, :refund_receipt_customer_dependency_ambiguous}
      end
    end
  end

  defp account_reads(tenant_id, payload) do
    account_ids =
      [Map.get(payload, "deposit_to_account_id") | line_account_ids(payload)]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map(&normalize_uuid_reference/1)
      |> Enum.uniq()
      |> Enum.sort()

    cond do
      Enum.any?(account_ids, &(Ecto.UUID.cast(&1) == :error)) ->
        {:error, :refund_receipt_account_id_invalid}

      account_ids == [] ->
        {:ok, []}

      true ->
        accounts =
          Account
          |> where([account], account.tenant_id == ^tenant_id and account.id in ^account_ids)
          |> order_by([account], asc: account.id)
          |> lock("FOR SHARE")
          |> Repo.all()

        if Enum.map(accounts, &to_string(&1.id)) == account_ids do
          {:ok, Enum.map(accounts, &entity_read(&1, "account"))}
        else
          {:error, :refund_receipt_account_dependency_invalid}
        end
    end
  end

  defp validate_effective_accounts(payload, accounts) do
    authenticated = MapSet.new(accounts, & &1["id"])

    references =
      [Map.get(payload, "deposit_to_account_id") | line_account_ids(payload)]
      |> Enum.reject(&(&1 in [nil, ""]))

    if Enum.all?(references, &MapSet.member?(authenticated, normalize_uuid_reference(&1))),
      do: :ok,
      else: {:error, :refund_receipt_account_dependency_changed}
  end

  defp line_account_ids(payload) do
    payload
    |> Map.get("lines", [])
    |> Enum.map(fn line ->
      detail = Map.get(line, "detail") || %{}
      Map.get(line, "account_id") || Map.get(detail, "account_id")
    end)
  end

  defp persistence_payload(payload_map, opts) do
    dependencies = Keyword.fetch!(opts, :authenticated_dependency_context)
    customer = dependencies.customer
    payload = RefundReceiptCodec.normalize_payload(payload_map)

    payload =
      if customer,
        do: Map.put(payload, "customer_id", customer["id"]),
        else: payload

    snapshot = customer && customer["address_snapshot"]

    if is_map(snapshot) and map_size(snapshot) > 0 and
         Keyword.get(opts, :command_action) != :update do
      Enum.reduce(snapshot, payload, fn {key, value}, acc ->
        Map.put(acc, Atom.to_string(key), value)
      end)
    else
      payload
    end
  end

  defp entity_read(entity, type, reference \\ nil) do
    %{
      "connection_id" => entity.connection_id && to_string(entity.connection_id),
      "entity" => type,
      "id" => to_string(entity.id),
      "reference" => reference,
      "reference_domain" => reference_domain(reference),
      "source_id" => entity.source_id,
      "source_system" => entity.source_system,
      "tenant_id" => to_string(entity.tenant_id)
    }
  end

  defp locator_connection(query, nil), do: where(query, [receipt], is_nil(receipt.connection_id))

  defp locator_connection(query, connection_id),
    do: where(query, [receipt], receipt.connection_id == ^connection_id)

  defp dependency_connection(query, nil),
    do: where(query, [customer], is_nil(customer.connection_id))

  defp dependency_connection(query, connection_id),
    do: where(query, [customer], customer.connection_id == ^connection_id)

  defp ash_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp ash_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  defp preserve_currency_scale(attrs) do
    Enum.reduce(@monetary_fields, attrs, fn field, acc ->
      Map.update(acc, field, nil, &currency_decimal/1)
    end)
  end

  defp currency_decimal(%Decimal{exp: exponent} = value),
    do: Decimal.round(value, max(2, -exponent))

  defp currency_decimal(value) when is_binary(value),
    do: value |> Decimal.new() |> currency_decimal()

  defp currency_decimal(value), do: value

  defp atom_string(nil), do: nil
  defp atom_string(value) when is_atom(value), do: Atom.to_string(value)
  defp atom_string(value), do: value

  defp normalize_uuid_reference(value) do
    case Ecto.UUID.cast(value) do
      {:ok, normalized} -> normalized
      :error -> value
    end
  end

  defp reference_domain(nil), do: nil

  defp reference_domain(reference) do
    if Ecto.UUID.cast(reference) == :error, do: "source_locator", else: "id"
  end

  defp normalize_line_key(%{line_key: line_key, line_ref: line_ref} = line) do
    case InvoiceLineIdentity.stable_key(line_key, line_ref) do
      nil -> line
      key -> %{line | line_key: key}
    end
  end

  defp normalize_line_key(%{} = line) do
    line_key = Map.get(line, :line_key) || Map.get(line, "line_key")
    line_ref = Map.get(line, :line_ref) || Map.get(line, "line_ref")

    case InvoiceLineIdentity.stable_key(line_key, line_ref) do
      nil ->
        line

      key ->
        if Enum.any?(Map.keys(line), &is_atom/1),
          do: Map.put(line, :line_key, key),
          else: Map.put(line, "line_key", key)
    end
  end

  defp normalize_line_key(line), do: line
end
