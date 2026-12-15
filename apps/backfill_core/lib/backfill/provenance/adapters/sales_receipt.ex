# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.Adapters.SalesReceipt do
  @moduledoc """
  SalesReceipt persistence and dependency authentication for the shared writer.

  This adapter owns ordinary, unlinked SalesReceipt commands. Bank-linked
  automation stays in the shared bank host; an ordinary command fails closed
  when its target is bank-linked.
  """

  import Ecto.Query

  alias Ash.Changeset
  alias Backfill.Addresses.Snapshot
  alias Backfill.Documents.{LinesPersistence, Versioning}
  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.ReactorHelpers
  alias Backfill.Platform.EntitySerializer
  alias Backfill.Provenance.Codecs.SalesReceipt, as: SalesReceiptCodec

  alias Backfill.Provenance.{
    Digest,
    InvoiceLineIdentity,
    NativeDependencyEvidence
  }

  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, Customer, SalesReceipt}

  @behaviour Backfill.Provenance.ResourceAdapter

  @document_type "finance.sales_receipt"
  @semantic_actions SalesReceiptCodec.semantic_actions()

  @persisted_fields ~w(
    receipt_number document_number subsidiary_id amount total_amount currency document_date effective_date
    receipt_date sales_rep_id ship_method description category customer_name revenue_account_id
    revenue_account_code deposit_account_id metadata billing_address shipping_address billing_state
    billing_country_code subtotal tax_amount discount_amount
  )a
  @monetary_fields ~w(
    amount total_amount subtotal tax_amount discount_amount
  )a

  # Corrections cannot rewrite immutable address snapshots.
  @preserved_correction_fields ~w(
    billing_address shipping_address billing_state billing_country_code
  )a

  @impl true
  def resource, do: SalesReceipt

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
      SalesReceipt
      |> where(
        [memo],
        memo.tenant_id == ^tenant_id and memo.source_system == ^locator["source_system"] and
          memo.source_id == ^locator["source_id"]
      )
      |> locator_connection(locator["connection_id"])

    case Repo.all(query) do
      [] -> nil
      [memo] -> memo
      _duplicates -> raise ArgumentError, "sales_receipt target locator is ambiguous"
    end
  end

  @impl true
  def get_document(tenant_id, document_id) do
    Finance.get_sales_receipt!(document_id,
      tenant: tenant_id,
      authorize?: false,
      not_found_error?: false
    )
  end

  @impl true
  def prepare_dependencies(tenant, opts) do
    with {:ok, payload} <- Keyword.fetch(opts, :provenance_payload),
         payload = SalesReceiptCodec.normalize_payload(payload),
         :ok <- validate_ordinary_payload(payload),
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
      :error -> {:error, :sales_receipt_dependency_payload_missing}
      {:error, _reason} = error -> error
    end
  end

  @impl true
  def effective_dependencies(document, plan) do
    effective_payload =
      plan.input_payload
      |> SalesReceiptCodec.normalize_payload()

    hook_execution = plan.hook_plan

    with {:ok, accounts} <- account_reads(plan.tenant_id, effective_payload),
         {:ok, customer} <- effective_customer_read(plan.tenant_id, document, plan.customer),
         :ok <- validate_effective_accounts(effective_payload, accounts),
         :ok <- validate_bank_linkage(document) do
      entity_reads = %{
        "accounts" => accounts,
        "customer" => customer,
        "schema_version" => 1
      }

      bank_linkage = bank_linkage(document.bank_transaction_id)

      dependencies = %{
        "bank_linkage" => bank_linkage,
        "entity_reads" => entity_reads,
        "hook_execution" => hook_execution
      }

      {:ok,
       Map.put(
         dependencies,
         "dependency_digest",
         Digest.component("sales-receipt-dependencies", dependencies)
       )}
    end
  end

  @impl true
  def rejected_dependencies(plan, reason) do
    hook_execution = NativeDependencyEvidence.reject(plan.hook_plan, reason)

    entity_reads = %{
      "accounts" => plan.accounts,
      "customer" => plan.customer && Map.drop(plan.customer, ["address_snapshot"]),
      "schema_version" => 1
    }

    bank_linkage = bank_linkage(Map.get(plan.input_payload, "bank_transaction_id"))

    dependencies = %{
      "bank_linkage" => bank_linkage,
      "entity_reads" => entity_reads,
      "hook_execution" => hook_execution
    }

    Map.put(
      dependencies,
      "dependency_digest",
      Digest.component("sales-receipt-dependencies", dependencies)
    )
  end

  @impl true
  def create_document(tenant, _canonical, payload_map, opts) do
    payload_map = persistence_payload(payload_map, opts)
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    attrs =
      %{
        tenant_id: tenant.id,
        connection_id: Map.get(payload_map, "connection_id"),
        source_system: Map.get(payload_map, "source_system"),
        source_id: Map.get(payload_map, "source_id"),
        receipt_number: Map.get(payload_map, "receipt_number"),
        document_number: Map.get(payload_map, "document_number"),
        subsidiary_id: Map.get(payload_map, "subsidiary_id"),
        customer_id: Map.get(payload_map, "customer_id"),
        approval_status: persisted_approval_status(payload_map),
        currency: Map.get(payload_map, "currency"),
        amount: Map.get(payload_map, "amount"),
        total_amount: Map.get(payload_map, "total_amount"),
        subtotal: Map.get(payload_map, "subtotal"),
        tax_amount: Map.get(payload_map, "tax_amount"),
        discount_amount: Map.get(payload_map, "discount_amount"),
        document_date: Map.get(payload_map, "document_date"),
        effective_date: Map.get(payload_map, "effective_date"),
        receipt_date: Map.get(payload_map, "receipt_date"),
        sales_rep_id: Map.get(payload_map, "sales_rep_id"),
        ship_method: Map.get(payload_map, "ship_method"),
        description: Map.get(payload_map, "memo"),
        category: Map.get(payload_map, "category"),
        customer_name: Map.get(payload_map, "customer_name"),
        revenue_account_id: Map.get(payload_map, "revenue_account_id"),
        revenue_account_code: Map.get(payload_map, "revenue_account_code"),
        deposit_account_id: Map.get(payload_map, "deposit_to_account_id"),
        metadata: Map.get(payload_map, "metadata"),
        billing_address: Map.get(payload_map, "billing_address"),
        shipping_address: Map.get(payload_map, "shipping_address"),
        billing_state: Map.get(payload_map, "billing_state"),
        billing_country_code: Map.get(payload_map, "billing_country_code")
      }
      |> preserve_currency_scale()

    changeset =
      SalesReceipt
      |> Changeset.for_create(:ingest, attrs, ash_opts)
      |> Changeset.set_context(%{
        provenance_sales_receipt_writer?: true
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
      |> Map.new(fn field ->
        {field, persisted_field_value(document, payload_map, field, opts)}
      end)
      |> Map.put(:customer_id, Map.get(payload_map, "customer_id"))
      |> preserve_currency_scale()

    changeset =
      document
      |> Changeset.for_update(:update, attrs, ash_opts)
      |> Changeset.set_context(%{
        provenance_sales_receipt_writer?: true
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
        :submit ->
          {:submit_for_approval, %{}}

        :approve ->
          {:approve, %{approved_by: ReactorHelpers.approval_actor_label(opts)}}

        :reject ->
          {:reject, %{}}

        :void ->
          {:void, %{}}

        :delete ->
          {:void, %{}}
      end

    action_context = %{
      provenance_sales_receipt_writer?: true
    }

    action_opts =
      if action in [:submit, :approve] do
        Keyword.put(
          ash_opts,
          :private_arguments,
          %{provenance_accepted_at: Keyword.fetch!(opts, :accepted_at)}
        )
      else
        ash_opts
      end

    changeset =
      document
      |> Changeset.for_update(
        ash_action,
        attrs,
        Keyword.put(action_opts, :context, action_context)
      )
      |> Changeset.set_context(action_context)
      |> maybe_force_accepted_time(action, Keyword.fetch!(opts, :accepted_at))

    Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
  end

  def semantic_action(_tenant, _document, :destroy, _canonical, _payload, _opts),
    do: {:error, :sales_receipt_physical_destroy_forbidden}

  def semantic_action(_tenant, _document, action, _canonical, _payload, _opts),
    do: {:error, {:sales_receipt_semantic_action_not_supported, action}}

  @impl true
  def effective_payload(input_payload, document) do
    persisted = get_document(document.tenant_id, document.id) || document

    input_payload
    |> Map.merge(%{
      "source_id" => persisted.source_id,
      "source_system" => persisted.source_system,
      "connection_id" => persisted.connection_id,
      "receipt_number" => persisted.receipt_number,
      "document_number" => persisted.document_number,
      "subsidiary_id" => persisted.subsidiary_id,
      "customer_id" => persisted.customer_id,
      "customer_name" => persisted.customer_name,
      "approval_status" => atom_string(persisted.approval_status),
      "status" => atom_string(persisted.approval_status),
      "submitted_at" => persisted.submitted_at,
      "approved_at" => persisted.approved_at,
      "approved_by" => persisted.approved_by,
      "currency" => persisted.currency,
      "amount" => persisted.amount,
      "total_amount" => persisted.total_amount,
      "subtotal" => persisted.subtotal,
      "tax_amount" => persisted.tax_amount,
      "discount_amount" => persisted.discount_amount,
      "document_date" => persisted.document_date,
      "effective_date" => persisted.effective_date,
      "receipt_date" => persisted.receipt_date,
      "sales_rep_id" => persisted.sales_rep_id,
      "ship_method" => persisted.ship_method,
      "memo" => persisted.description,
      "category" => persisted.category,
      "revenue_account_id" => persisted.revenue_account_id,
      "revenue_account_code" => persisted.revenue_account_code,
      "deposit_to_account_id" => persisted.deposit_account_id,
      "bank_transaction_id" => persisted.bank_transaction_id,
      "metadata" => persisted.metadata || %{},
      "billing_address" => persisted.billing_address,
      "shipping_address" => persisted.shipping_address,
      "billing_state" => persisted.billing_state,
      "billing_country_code" => persisted.billing_country_code
    })
    |> SalesReceiptCodec.normalize_payload()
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
      occurred_at: document.receipt_date,
      receipt_date: document.receipt_date,
      status: document.approval_status,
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
  def operation(%{"semantic_action" => "void"}, _base), do: :void
  def operation(%{"semantic_action" => "delete"}, _base), do: :tombstone

  def operation(%{"semantic_action" => action}, _base) when action in ~w(submit approve reject),
    do: :patch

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

    NativeDependencyEvidence.attest("SalesReceipt", action_type, hook_opts)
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
          connection_id = Map.get(payload, "connection_id")

          Customer
          |> where(
            [customer],
            customer.tenant_id == ^tenant_id and
              customer.source_system == ^source_system and
              customer.source_id == ^reference
          )
          |> dependency_connection(connection_id)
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
          {:error, :sales_receipt_customer_dependency_missing}

        _duplicates ->
          {:error, :sales_receipt_customer_dependency_ambiguous}
      end
    end
  end

  defp effective_customer_read(_tenant_id, %{customer_id: nil}, _prepared), do: {:ok, nil}

  defp effective_customer_read(tenant_id, %{customer_id: customer_id}, prepared) do
    Customer
    |> where(
      [customer],
      customer.tenant_id == ^tenant_id and customer.id == ^customer_id
    )
    |> lock("FOR SHARE")
    |> Repo.all()
    |> case do
      [customer] ->
        reference = prepared && prepared["reference"]
        {:ok, entity_read(customer, "customer", reference)}

      [] ->
        {:error, :sales_receipt_customer_dependency_changed}

      _duplicates ->
        {:error, :sales_receipt_customer_dependency_ambiguous}
    end
  end

  defp account_reads(tenant_id, payload) do
    account_ids =
      [
        Map.get(payload, "revenue_account_id"),
        Map.get(payload, "deposit_to_account_id")
        | payload
          |> Map.get("lines", [])
          |> Enum.flat_map(fn line ->
            [
              Map.get(line, "account_id"),
              get_in(line, ["detail", "account_id"])
            ]
          end)
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map(&normalize_uuid_reference/1)
      |> Enum.uniq()
      |> Enum.sort()

    cond do
      Enum.any?(account_ids, &(Ecto.UUID.cast(&1) == :error)) ->
        {:error, :sales_receipt_account_id_invalid}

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
          {:error, :sales_receipt_account_dependency_invalid}
        end
    end
  end

  defp validate_effective_accounts(payload, accounts) do
    authenticated = MapSet.new(accounts, & &1["id"])

    valid? =
      [
        Map.get(payload, "revenue_account_id"),
        Map.get(payload, "deposit_to_account_id")
        | payload
          |> Map.get("lines", [])
          |> Enum.flat_map(fn line ->
            [Map.get(line, "account_id"), get_in(line, ["detail", "account_id"])]
          end)
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.all?(&MapSet.member?(authenticated, &1))

    if valid?, do: :ok, else: {:error, :sales_receipt_account_dependency_changed}
  end

  defp bank_linkage(bank_transaction_id) do
    %{
      "authority" => "ordinary_unlinked_only",
      "bank_transaction_id" => bank_transaction_id && to_string(bank_transaction_id),
      "schema_version" => 1
    }
  end

  defp validate_bank_linkage(%{bank_transaction_id: nil}), do: :ok

  defp validate_bank_linkage(_document),
    do: {:error, :sales_receipt_bank_linked_shared_host_required}

  defp validate_ordinary_payload(%{"bank_transaction_id" => id}) when id not in [nil, ""],
    do: {:error, :sales_receipt_bank_linked_shared_host_required}

  defp validate_ordinary_payload(_payload), do: :ok

  defp persistence_payload(payload_map, opts) do
    dependencies = Keyword.fetch!(opts, :authenticated_dependency_context)
    customer = dependencies.customer
    payload = SalesReceiptCodec.normalize_payload(payload_map)

    payload =
      if customer,
        do: Map.put(payload, "customer_id", customer["id"]),
        else: payload

    payload =
      payload
      |> Map.update(
        "category",
        get_in(payload, ["metadata", "category"]),
        &(&1 || get_in(payload, ["metadata", "category"]))
      )
      |> Map.update(
        "customer_name",
        get_in(payload, ["metadata", "customer_name"]),
        &(&1 || get_in(payload, ["metadata", "customer_name"]))
      )
      |> Map.update(
        "amount",
        Map.get(payload, "total_amount"),
        &(&1 || Map.get(payload, "total_amount"))
      )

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

  defp persisted_approval_status(payload) do
    case Map.get(payload, "approval_status") || Map.get(payload, "status") do
      status when status in ~w(draft pending_approval approved rejected void) ->
        String.to_existing_atom(status)

      status when status in [:draft, :pending_approval, :approved, :rejected, :void] ->
        status

      "closed" ->
        :approved

      _missing_or_unknown ->
        :draft
    end
  end

  defp persisted_field_value(document, payload, field, opts) do
    value =
      case field do
        :receipt_number -> Map.get(payload, "receipt_number", document.receipt_number)
        :document_number -> Map.get(payload, "document_number", document.document_number)
        :description -> Map.get(payload, "memo")
        :deposit_account_id -> Map.get(payload, "deposit_to_account_id")
        _field -> Map.get(payload, Atom.to_string(field))
      end

    if Keyword.get(opts, :command_action) == :update and
         field in @preserved_correction_fields do
      Map.get(document, field)
    else
      value
    end
  end

  defp maybe_force_accepted_time(changeset, :submit, accepted_at),
    do: Changeset.force_change_attribute(changeset, :submitted_at, accepted_at)

  defp maybe_force_accepted_time(changeset, :approve, accepted_at),
    do: Changeset.force_change_attribute(changeset, :approved_at, accepted_at)

  defp maybe_force_accepted_time(changeset, _action, _accepted_at), do: changeset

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

  defp locator_connection(query, nil), do: where(query, [memo], is_nil(memo.connection_id))

  defp locator_connection(query, connection_id),
    do: where(query, [memo], memo.connection_id == ^connection_id)

  defp dependency_connection(query, nil),
    do: where(query, [customer], is_nil(customer.connection_id))

  defp dependency_connection(query, connection_id),
    do: where(query, [customer], customer.connection_id == ^connection_id)

  defp ash_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp ash_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  defp preserve_currency_scale(attrs) do
    Enum.reduce(@monetary_fields, attrs, fn field, acc ->
      if Map.has_key?(acc, field) do
        Map.update!(acc, field, &currency_decimal/1)
      else
        acc
      end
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
