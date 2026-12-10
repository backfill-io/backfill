# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.Adapters.Deposit do
  @moduledoc """
  Deposit persistence and dependency authentication for the shared writer.

  Ordinary Deposit lines may reference existing Payments and SalesReceipts, but
  they do not mutate those documents. The adapter authenticates each referenced
  UUID, source identity, material amount/customer fields, and exact canonical
  head before the Deposit occurrence can commit.
  """

  import Ecto.Query

  alias Ash.Changeset
  alias Backfill.Documents.{LinesPersistence, Versioning}
  alias Backfill.Domains.Banking
  alias Backfill.Platform.EntitySerializer
  alias Backfill.Provenance.Codecs.Deposit, as: DepositCodec

  alias Backfill.Provenance.{
    Digest,
    InvoiceLineIdentity,
    NativeDependencyEvidence,
    StoredIntegrity
  }

  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, Customer, Deposit, Payment, SalesReceipt}

  @behaviour Backfill.Provenance.ResourceAdapter

  @document_type "finance.deposit"
  @semantic_actions DepositCodec.semantic_actions()
  @linked_document_types ~w(payment sales_receipt)
  @payment_document_types ~w(finance.payment payment)
  @sales_receipt_document_types ~w(finance.sales_receipt sales_receipt)

  @persisted_fields ~w(
    document_number status currency total_amount deposit_date subsidiary_id memo
    deposit_to_account_id line_count cashback_amount metadata
  )a
  @monetary_fields ~w(total_amount cashback_amount)a

  @impl true
  def resource, do: Deposit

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
      Deposit
      |> where(
        [deposit],
        deposit.tenant_id == ^tenant_id and
          deposit.source_system == ^locator["source_system"] and
          deposit.source_id == ^locator["source_id"]
      )
      |> locator_connection(locator["connection_id"])

    case Repo.all(query) do
      [] -> nil
      [deposit] -> deposit
      _duplicates -> raise ArgumentError, "deposit target locator is ambiguous"
    end
  end

  @impl true
  def get_document(tenant_id, document_id) do
    Banking.get_canonical_deposit!(document_id,
      tenant: tenant_id,
      authorize?: false,
      not_found_error?: false
    )
  end

  @impl true
  def prepare_dependencies(tenant, opts) do
    with {:ok, payload} <- Keyword.fetch(opts, :provenance_payload),
         payload = DepositCodec.normalize_payload(payload),
         :ok <- validate_ordinary_payload(payload),
         :ok <- validate_line_identity(payload),
         :ok <- validate_account_authority(payload),
         {:ok, hook_plan} <- prepare_native_attestation(opts),
         {:ok, accounts} <- account_reads(tenant.id, payload),
         {:ok, customers} <- customer_reads(tenant.id, payload),
         {:ok, source_documents} <- linked_document_reads(tenant.id, payload) do
      {:ok,
       %{
         accounts: accounts,
         customers: customers,
         hook_plan: hook_plan,
         input_payload: payload,
         source_documents: source_documents,
         tenant_id: tenant.id
       }}
    else
      :error -> {:error, :deposit_dependency_payload_missing}
      {:error, _reason} = error -> error
    end
  end

  @impl true
  def effective_dependencies(_document, plan) do
    effective_payload =
      plan.input_payload
      |> DepositCodec.normalize_payload()

    hook_execution = plan.hook_plan

    with :ok <- validate_ordinary_payload(effective_payload),
         :ok <- validate_line_identity(effective_payload),
         :ok <- validate_account_authority(effective_payload),
         {:ok, accounts} <- account_reads(plan.tenant_id, effective_payload),
         {:ok, customers} <- customer_reads(plan.tenant_id, effective_payload),
         {:ok, source_documents} <-
           linked_document_reads(plan.tenant_id, effective_payload),
         :ok <- validate_effective_accounts(effective_payload, accounts) do
      entity_reads = %{
        "accounts" => accounts,
        "customers" => customers,
        "source_documents" => source_documents,
        "schema_version" => 1
      }

      dependencies = %{
        "bank_linkage" => bank_linkage(),
        "entity_reads" => entity_reads,
        "hook_execution" => hook_execution
      }

      {:ok,
       Map.put(
         dependencies,
         "dependency_digest",
         Digest.component("deposit-dependencies", dependencies)
       )}
    end
  end

  @impl true
  def rejected_dependencies(plan, reason) do
    dependencies = %{
      "bank_linkage" => bank_linkage(),
      "entity_reads" => %{
        "accounts" => plan.accounts,
        "customers" => plan.customers,
        "source_documents" => plan.source_documents,
        "schema_version" => 1
      },
      "hook_execution" => NativeDependencyEvidence.reject(plan.hook_plan, reason)
    }

    Map.put(
      dependencies,
      "dependency_digest",
      Digest.component("deposit-dependencies", dependencies)
    )
  end

  @impl true
  def create_document(tenant, _canonical, payload_map, opts) do
    payload_map = persistence_payload(payload_map)

    with :ok <- validate_create_status(payload_map) do
      actor = Keyword.get(opts, :actor)
      ash_opts = ash_opts(tenant.id, actor)

      attrs =
        payload_map
        |> persisted_attrs()
        |> Map.merge(%{
          tenant_id: tenant.id,
          connection_id: Map.get(payload_map, "connection_id"),
          source_system: Map.get(payload_map, "source_system"),
          source_id: Map.get(payload_map, "source_id")
        })

      changeset =
        Deposit
        |> Changeset.for_create(:ingest, attrs, ash_opts)
        |> Changeset.set_context(%{
          provenance_deposit_writer?: true
        })

      Ash.create(changeset, Keyword.put(ash_opts, :return_notifications?, true))
    end
  end

  @impl true
  def update_document(tenant, document, _canonical, payload_map, opts) do
    payload_map = persistence_payload(payload_map)

    with :ok <- validate_replacement_status(document, payload_map) do
      actor = Keyword.get(opts, :actor)
      ash_opts = ash_opts(tenant.id, actor)

      attrs =
        payload_map
        |> persisted_attrs()

      changeset =
        document
        |> Changeset.for_update(:update, attrs, ash_opts)
        |> Changeset.set_context(%{
          provenance_deposit_writer?: true
        })

      Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
    end
  end

  @impl true
  def semantic_action(tenant, document, action, _canonical, _payload, opts)
      when action in @semantic_actions do
    with {:ok, status} <- lifecycle_status(document.status, action) do
      actor = Keyword.get(opts, :actor)
      ash_opts = ash_opts(tenant.id, actor)

      action_context = %{
        provenance_deposit_writer?: true,
        skip_hooks: true
      }

      document
      |> Changeset.for_update(
        :update,
        %{status: status},
        Keyword.put(ash_opts, :context, action_context)
      )
      |> Changeset.set_context(action_context)
      |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true))
    end
  end

  def semantic_action(_tenant, _document, :destroy, _canonical, _payload, _opts),
    do: {:error, :deposit_physical_destroy_forbidden}

  def semantic_action(_tenant, _document, action, _canonical, _payload, _opts),
    do: {:error, {:deposit_semantic_action_not_supported, action}}

  @impl true
  def effective_payload(input_payload, document) do
    persisted = get_document(document.tenant_id, document.id) || document

    input_payload
    |> Map.merge(%{
      "source_id" => persisted.source_id,
      "source_system" => persisted.source_system,
      "connection_id" => persisted.connection_id,
      "subsidiary_id" => persisted.subsidiary_id,
      "document_number" => persisted.document_number,
      "status" => atom_string(persisted.status),
      "currency" => persisted.currency,
      "total_amount" => persisted.total_amount,
      "deposit_date" => persisted.deposit_date,
      "memo" => persisted.memo,
      "deposit_to_account_id" => persisted.deposit_to_account_id,
      "cashback_amount" => persisted.cashback_amount,
      "metadata" => persisted.metadata || %{}
    })
    |> DepositCodec.normalize_payload()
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
      document_date: document.deposit_date,
      effective_date: document.deposit_date,
      occurred_at: document.deposit_date,
      deposit_date: document.deposit_date,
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

    NativeDependencyEvidence.attest("Deposit", action_type, hook_opts)
  end

  defp account_reads(tenant_id, payload) do
    account_ids = account_ids(payload)

    cond do
      Enum.any?(account_ids, &(Ecto.UUID.cast(&1) == :error)) ->
        {:error, :deposit_account_id_invalid}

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
          {:ok, Enum.map(accounts, &account_read/1)}
        else
          {:error, :deposit_account_dependency_invalid}
        end
    end
  end

  defp validate_effective_accounts(payload, accounts) do
    authenticated = MapSet.new(accounts, & &1["id"])

    if Enum.all?(account_ids(payload), &MapSet.member?(authenticated, &1)),
      do: :ok,
      else: {:error, :deposit_account_dependency_changed}
  end

  defp account_ids(payload) do
    line_ids =
      payload
      |> Map.get("lines", [])
      |> Enum.map(&Map.get(&1, "account_id"))

    cashback_account_id =
      if positive_decimal?(Map.get(payload, "cashback_amount")),
        do: Map.get(payload, "cashback_account_id"),
        else: nil

    [
      Map.get(payload, "deposit_to_account_id"),
      cashback_account_id
      | line_ids
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map(&normalize_uuid_reference/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp customer_reads(tenant_id, payload) do
    customer_ids =
      payload
      |> Map.get("lines", [])
      |> Enum.map(&Map.get(&1, "customer_id"))
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map(&normalize_uuid_reference/1)
      |> Enum.uniq()
      |> Enum.sort()

    cond do
      Enum.any?(customer_ids, &(Ecto.UUID.cast(&1) == :error)) ->
        {:error, :deposit_customer_id_invalid}

      customer_ids == [] ->
        {:ok, []}

      true ->
        customers =
          Customer
          |> where([customer], customer.tenant_id == ^tenant_id and customer.id in ^customer_ids)
          |> order_by([customer], asc: customer.id)
          |> lock("FOR SHARE")
          |> Repo.all()

        if Enum.map(customers, &to_string(&1.id)) == customer_ids do
          {:ok,
           Enum.map(customers, fn customer ->
             entity_read(customer, "customer", to_string(customer.id))
           end)}
        else
          {:error, :deposit_customer_dependency_invalid}
        end
    end
  end

  defp linked_document_reads(tenant_id, payload) do
    lines =
      payload
      |> Map.get("lines", [])
      |> Enum.filter(&(Map.get(&1, "source_document_type") in @linked_document_types))
      |> Enum.sort_by(&{Map.get(&1, "source_document_type"), Map.get(&1, "source_document_id")})

    with :ok <- validate_linked_references(lines),
         {:ok, payments} <- lock_payments(tenant_id, linked_ids(lines, "payment")),
         {:ok, receipts} <-
           lock_sales_receipts(tenant_id, linked_ids(lines, "sales_receipt")) do
      lines
      |> Enum.reduce_while({:ok, []}, fn line, {:ok, reads} ->
        document =
          case Map.get(line, "source_document_type") do
            "payment" -> Map.fetch!(payments, Map.get(line, "source_document_id"))
            "sales_receipt" -> Map.fetch!(receipts, Map.get(line, "source_document_id"))
          end

        # credo:disable-for-next-line Credo.Check.Refactor.Nesting
        case linked_document_read(tenant_id, line, document) do
          {:ok, read} -> {:cont, {:ok, [read | reads]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, reads} -> {:ok, Enum.reverse(reads)}
        {:error, _reason} = error -> error
      end
    end
  end

  defp validate_linked_references(lines) do
    references =
      Enum.map(lines, &{Map.get(&1, "source_document_type"), Map.get(&1, "source_document_id")})

    cond do
      Enum.any?(references, fn {_type, id} -> Ecto.UUID.cast(id) == :error end) ->
        {:error, :deposit_linked_document_id_invalid}

      length(references) != MapSet.size(MapSet.new(references)) ->
        {:error, :deposit_linked_document_duplicate}

      true ->
        :ok
    end
  end

  defp linked_ids(lines, type) do
    lines
    |> Enum.filter(&(Map.get(&1, "source_document_type") == type))
    |> Enum.map(&(Map.get(&1, "source_document_id") |> normalize_uuid_reference()))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp lock_payments(_tenant_id, []), do: {:ok, %{}}

  defp lock_payments(tenant_id, ids) do
    payments =
      Payment
      |> where([payment], payment.tenant_id == ^tenant_id and payment.id in ^ids)
      |> order_by([payment], asc: payment.id)
      |> lock("FOR SHARE")
      |> Repo.all()

    if Enum.map(payments, &to_string(&1.id)) == ids,
      do: {:ok, Map.new(payments, &{to_string(&1.id), &1})},
      else: {:error, :deposit_payment_dependency_missing}
  end

  defp lock_sales_receipts(_tenant_id, []), do: {:ok, %{}}

  defp lock_sales_receipts(tenant_id, ids) do
    receipts =
      SalesReceipt
      |> where([receipt], receipt.tenant_id == ^tenant_id and receipt.id in ^ids)
      |> order_by([receipt], asc: receipt.id)
      |> lock("FOR SHARE")
      |> Repo.all()

    if Enum.map(receipts, &to_string(&1.id)) == ids,
      do: {:ok, Map.new(receipts, &{to_string(&1.id), &1})},
      else: {:error, :deposit_sales_receipt_dependency_missing}
  end

  defp linked_document_read(tenant_id, line, %Payment{} = payment) do
    with {:ok, head} <- linked_head(tenant_id, payment.id, @payment_document_types),
         :ok <- validate_payment_head(payment, head.payload),
         :ok <- validate_payment_line(line, payment) do
      {:ok,
       linked_read(
         line,
         payment,
         head,
         payment.amount,
         payment.customer_id,
         payment.status
       )}
    end
  end

  defp linked_document_read(tenant_id, line, %SalesReceipt{} = receipt) do
    with {:ok, head} <- linked_head(tenant_id, receipt.id, @sales_receipt_document_types),
         :ok <- validate_sales_receipt_head(receipt, head.payload),
         :ok <- validate_sales_receipt_line(line, receipt) do
      {:ok,
       linked_read(
         line,
         receipt,
         head,
         receipt.total_amount || receipt.amount,
         receipt.customer_id,
         receipt.approval_status
       )}
    end
  end

  defp linked_head(tenant_id, document_id, document_types) do
    case StoredIntegrity.current_head(tenant_id, document_id, document_types) do
      {:ok, head} -> {:ok, head}
      {:error, :stored_history_missing} -> {:error, :deposit_linked_document_head_missing}
      {:error, _reason} -> {:error, :deposit_linked_document_head_integrity_invalid}
    end
  end

  defp validate_payment_head(payment, payload) do
    validations = [
      source_identity_matches?(payment, payload),
      decimal_equal?(
        payment.amount,
        Map.get(payload, "amount") || Map.get(payload, "total_amount")
      ),
      equal_string?(payment.currency, Map.get(payload, "currency")),
      equal_uuid?(payment.customer_id, Map.get(payload, "customer_id")),
      equal_string?(payment.status, Map.get(payload, "status"))
    ]

    if Enum.all?(validations),
      do: :ok,
      else: {:error, :deposit_payment_head_entity_mismatch}
  end

  defp validate_sales_receipt_head(receipt, payload) do
    head_amount = Map.get(payload, "total_amount") || Map.get(payload, "amount")
    head_status = Map.get(payload, "approval_status") || Map.get(payload, "status")

    validations = [
      source_identity_matches?(receipt, payload),
      decimal_equal?(receipt.total_amount || receipt.amount, head_amount),
      equal_string?(receipt.currency, Map.get(payload, "currency")),
      equal_uuid?(receipt.customer_id, Map.get(payload, "customer_id")),
      equal_string?(receipt.approval_status, head_status)
    ]

    if Enum.all?(validations),
      do: :ok,
      else: {:error, :deposit_sales_receipt_head_entity_mismatch}
  end

  defp validate_payment_line(line, payment) do
    valid? =
      Map.get(line, "source_document_id") == to_string(payment.id) and
        optional_member?(Map.get(line, "source_document_number"), [payment.source_id]) and
        decimal_equal?(Map.get(line, "amount"), payment.amount) and
        optional_equal_string?(Map.get(line, "currency"), payment.currency) and
        equal_uuid?(Map.get(line, "customer_id"), payment.customer_id) and
        payment.status in [:pending, :completed]

    if valid?, do: :ok, else: {:error, :deposit_payment_line_mismatch}
  end

  defp validate_sales_receipt_line(line, receipt) do
    document_numbers =
      [receipt.receipt_number, receipt.document_number, receipt.source_id]
      |> Enum.reject(&(&1 in [nil, ""]))

    valid? =
      Map.get(line, "source_document_id") == to_string(receipt.id) and
        optional_member?(Map.get(line, "source_document_number"), document_numbers) and
        decimal_equal?(Map.get(line, "amount"), receipt.total_amount || receipt.amount) and
        optional_equal_string?(Map.get(line, "currency"), receipt.currency) and
        equal_uuid?(Map.get(line, "customer_id"), receipt.customer_id) and
        receipt.approval_status != :void

    if valid?, do: :ok, else: {:error, :deposit_sales_receipt_line_mismatch}
  end

  defp source_identity_matches?(document, payload) do
    equal_string?(document.source_system, Map.get(payload, "source_system")) and
      equal_string?(document.source_id, Map.get(payload, "source_id")) and
      equal_uuid?(document.connection_id, Map.get(payload, "connection_id"))
  end

  defp linked_read(line, document, head, amount, customer_id, status) do
    %{
      "amount" => decimal_string(amount),
      "connection_id" => uuid_string(document.connection_id),
      "currency" => document.currency,
      "customer_id" => uuid_string(customer_id),
      "document_type" => head.document_type,
      "entity" => Map.get(line, "source_document_type"),
      "assignment_id" => Map.get(line, "line_key"),
      "content_hash" => head.content_hash,
      "id" => to_string(document.id),
      "reference" => Map.get(line, "source_document_id"),
      "reference_domain" => "id",
      "source_document_number" => Map.get(line, "source_document_number"),
      "source_id" => document.source_id,
      "source_system" => document.source_system,
      "status" => atom_string(status),
      "tenant_id" => to_string(document.tenant_id),
      "version_id" => to_string(head.id),
      "version_sequence" => head.version_sequence
    }
  end

  defp validate_ordinary_payload(%{"bank_transaction_id" => id}) when id not in [nil, ""],
    do: {:error, :deposit_bank_linked_shared_host_required}

  defp validate_ordinary_payload(_payload), do: :ok

  defp validate_line_identity(payload) do
    lines = Map.get(payload, "lines", [])
    keys = Enum.map(lines, &Map.get(&1, "line_key"))
    types = Enum.map(lines, &Map.get(&1, "source_document_type"))

    cond do
      Enum.any?(keys, &(&1 in [nil, ""])) ->
        {:error, :deposit_line_key_missing}

      Enum.any?(keys, &InvoiceLineIdentity.unstable_ui_key?/1) ->
        {:error, :deposit_line_key_unstable}

      length(keys) != MapSet.size(MapSet.new(keys)) ->
        {:error, :deposit_line_key_duplicate}

      Enum.any?(types, &(&1 not in ["payment", "sales_receipt", "other"])) ->
        {:error, :deposit_line_source_document_type_invalid}

      Enum.any?(lines, &invalid_other_line?/1) ->
        {:error, :deposit_other_line_account_id_required}

      true ->
        :ok
    end
  end

  defp invalid_other_line?(%{"source_document_type" => "other"} = line) do
    Map.get(line, "source_document_id") not in [nil, ""] or
      Map.get(line, "account_id") in [nil, ""]
  end

  defp invalid_other_line?(_line), do: false

  # The branches authenticate every optional UUID authority as one fail-closed decision.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp validate_account_authority(payload) do
    deposit_account_id = Map.get(payload, "deposit_to_account_id")
    deposit_account_code = Map.get(payload, "deposit_to_account_code")
    cashback_account_id = Map.get(payload, "cashback_account_id")
    cashback_amount = Map.get(payload, "cashback_amount")

    cond do
      deposit_account_id in [nil, ""] ->
        {:error, :deposit_to_account_id_required}

      deposit_account_code not in [nil, ""] and deposit_account_id in [nil, ""] ->
        {:error, :deposit_to_account_id_required}

      Ecto.UUID.cast(deposit_account_id) == :error ->
        {:error, :deposit_account_id_invalid}

      cashback_account_id not in [nil, ""] and Ecto.UUID.cast(cashback_account_id) == :error ->
        {:error, :deposit_account_id_invalid}

      positive_decimal?(cashback_amount) and cashback_account_id in [nil, ""] ->
        {:error, :deposit_cashback_account_id_required}

      Enum.any?(account_ids(payload), &(Ecto.UUID.cast(&1) == :error)) ->
        {:error, :deposit_account_id_invalid}

      true ->
        :ok
    end
  end

  defp validate_create_status(payload) do
    case persisted_status(payload) do
      status when status in [:pending, :deposited] -> :ok
      :void -> {:error, :deposit_lifecycle_action_required}
      _invalid -> {:error, :deposit_status_invalid}
    end
  end

  defp validate_replacement_status(%{status: :pending}, payload) do
    if persisted_status(payload) in [:pending, :deposited],
      do: :ok,
      else: {:error, :deposit_lifecycle_action_required}
  end

  defp validate_replacement_status(%{status: :void}, _payload),
    do: {:error, :deposit_lifecycle_transition_invalid}

  defp validate_replacement_status(document, payload) do
    if persisted_status(payload) == document.status,
      do: :ok,
      else: {:error, :deposit_lifecycle_action_required}
  end

  defp lifecycle_status(status, action)
       when status in [:pending, :deposited] and action in [:void, :delete],
       do: {:ok, :void}

  defp lifecycle_status(_status, _action), do: {:error, :deposit_lifecycle_transition_invalid}

  defp persistence_payload(payload_map), do: DepositCodec.normalize_payload(payload_map)

  defp persisted_attrs(payload) do
    @persisted_fields
    |> Map.new(fn field ->
      value =
        case field do
          :status -> persisted_status(payload)
          :line_count -> length(Map.get(payload, "lines", []))
          _field -> Map.get(payload, Atom.to_string(field))
        end

      {field, value}
    end)
    |> preserve_currency_scale()
  end

  defp persisted_status(payload) do
    case Map.get(payload, "status") do
      status when status in ~w(pending deposited void) -> String.to_existing_atom(status)
      status when status in [:pending, :deposited, :void] -> status
      _missing_or_invalid -> :pending
    end
  end

  defp bank_linkage do
    %{
      "authority" => "ordinary_unlinked_only",
      "bank_transaction_id" => nil,
      "schema_version" => 1
    }
  end

  defp account_read(account) do
    account
    |> entity_read("account")
    |> Map.merge(%{
      "active" => account.active,
      "account_type" => account.type,
      "sub_type" => account.sub_type
    })
  end

  defp entity_read(entity, type, reference \\ nil) do
    %{
      "connection_id" => uuid_string(entity.connection_id),
      "entity" => type,
      "id" => to_string(entity.id),
      "reference" => reference,
      "reference_domain" => if(reference, do: "id"),
      "source_id" => entity.source_id,
      "source_system" => entity.source_system,
      "tenant_id" => to_string(entity.tenant_id)
    }
  end

  defp locator_connection(query, nil), do: where(query, [deposit], is_nil(deposit.connection_id))

  defp locator_connection(query, connection_id),
    do: where(query, [deposit], deposit.connection_id == ^connection_id)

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

  defp positive_decimal?(value) when value in [nil, ""], do: false

  defp positive_decimal?(value) do
    case Decimal.cast(value) do
      {:ok, decimal} -> Decimal.compare(decimal, 0) == :gt
      :error -> false
    end
  end

  defp decimal_equal?(left, right) when left in [nil, ""] and right in [nil, ""], do: true

  defp decimal_equal?(left, right) do
    with {:ok, left} <- Decimal.cast(left),
         {:ok, right} <- Decimal.cast(right) do
      Decimal.compare(left, right) == :eq
    else
      _invalid -> false
    end
  end

  defp decimal_string(nil), do: nil

  defp decimal_string(value) do
    case Decimal.cast(value) do
      {:ok, decimal} -> decimal |> Decimal.normalize() |> Decimal.to_string(:normal)
      :error -> to_string(value)
    end
  end

  defp optional_member?(value, _allowed) when value in [nil, ""], do: true
  defp optional_member?(value, allowed), do: value in allowed

  defp optional_equal_string?(value, _expected) when value in [nil, ""], do: true
  defp optional_equal_string?(value, expected), do: equal_string?(value, expected)

  defp equal_string?(left, right), do: atom_string(left) == atom_string(right)

  defp equal_uuid?(left, right), do: uuid_string(left) == uuid_string(right)

  defp uuid_string(nil), do: nil

  defp uuid_string(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> to_string(value)
    end
  end

  defp atom_string(nil), do: nil
  defp atom_string(value) when is_atom(value), do: Atom.to_string(value)
  defp atom_string(value), do: to_string(value)

  defp normalize_uuid_reference(value) do
    case Ecto.UUID.cast(value) do
      {:ok, normalized} -> normalized
      :error -> value
    end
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
