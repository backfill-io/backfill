# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.Adapters.BankTransfer do
  @moduledoc """
  BankTransfer persistence and dependency authentication for the shared writer.

  The adapter authenticates both transfer account UUIDs, the optional residual
  account UUID, and exact accepted-input FX terms before the root occurrence is
  written. For automated bank transfers, the caller must also authenticate the
  event that triggered the transfer.
  """

  import Ecto.Query

  alias Ash.Changeset
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.Banking
  alias Backfill.Inbound.Finance.ReactorHelpers

  alias Backfill.Provenance.{
    Digest,
    NativeDependencyEvidence,
    ResourceWriter
  }

  alias Backfill.Provenance.Codecs.BankTransfer, as: BankTransferCodec
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, BankTransfer}

  @behaviour Backfill.Provenance.ResourceAdapter

  @document_type "finance.bank_transfer"
  @semantic_actions BankTransferCodec.semantic_actions()

  @create_fields ~w(
    connection_id source_system source_id document_type subsidiary_id transfer_number amount
    currency destination_amount destination_currency exchange_rate residual_account_id
    residual_type transfer_date memo from_account_id to_account_id status metadata
  )a

  @update_fields ~w(
    subsidiary_id transfer_number amount currency destination_amount destination_currency
    exchange_rate residual_account_id residual_type transfer_date memo from_account_id
    to_account_id metadata
  )a

  @impl true
  def resource, do: BankTransfer

  @impl true
  def document_type, do: @document_type

  @impl true
  def normalize_canonical(canonical), do: canonical

  @impl true
  def locate_document(tenant_id, locator) do
    query =
      BankTransfer
      |> where(
        [transfer],
        transfer.tenant_id == ^tenant_id and
          transfer.source_system == ^locator["source_system"] and
          transfer.source_id == ^locator["source_id"]
      )
      |> locator_connection(locator["connection_id"])

    case Repo.all(query) do
      [] -> nil
      [transfer] -> transfer
      _duplicates -> raise ArgumentError, "bank_transfer target locator is ambiguous"
    end
  end

  @impl true
  def get_document(tenant_id, document_id) do
    Banking.get_bank_transfer!(document_id,
      tenant: tenant_id,
      authorize?: false,
      not_found_error?: false
    )
  end

  @impl true
  def prepare_dependencies(tenant, opts) do
    case Keyword.fetch(opts, :provenance_payload) do
      {:ok, payload} -> prepare_dependencies_with_payload(tenant, payload, opts)
      :error -> {:error, :bank_transfer_dependency_payload_missing}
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
           NativeDependencyEvidence.attest("BankTransfer", action_type, hook_opts),
         {:ok, entity_reads} <- authenticate_entity_reads(tenant.id, payload) do
      {:ok, %{entity_reads: entity_reads, hook_plan: hook_plan}}
    end
  end

  @impl true
  def effective_dependencies(document, %{entity_reads: entity_reads, hook_plan: hook_plan}) do
    hook_execution = hook_plan

    with :ok <- validate_effective_authority(document, entity_reads) do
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
    payload_map = BankTransferCodec.normalize_payload(payload_map)

    attrs =
      @create_fields
      |> Map.new(fn field -> {field, Map.get(payload_map, Atom.to_string(field))} end)
      |> Map.put(:tenant_id, tenant.id)
      |> Map.put(:document_type, @document_type)

    ResourceWriter.create_adapter_document(
      BankTransfer,
      :create,
      attrs,
      ash_opts,
      fn changeset ->
        changeset
        |> Changeset.set_context(%{
          provenance_bank_transfer_writer?: true
        })
      end
    )
  end

  @impl true
  def update_document(tenant, document, _canonical, payload_map, opts) do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)
    payload_map = BankTransferCodec.normalize_payload(payload_map)

    changeset =
      document
      |> Changeset.for_update(:update, %{}, ash_opts)
      |> Changeset.set_context(%{
        provenance_bank_transfer_writer?: true
      })

    changeset =
      Enum.reduce(@update_fields, changeset, fn field, acc ->
        Changeset.force_change_attribute(acc, field, Map.get(payload_map, Atom.to_string(field)))
      end)

    Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
  end

  @impl true
  def semantic_action(tenant, document, :approve, _canonical, payload, opts) do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)
    approved_by = Map.get(payload, "approved_by") || ReactorHelpers.approval_actor_label(opts)

    document
    |> Changeset.for_update(:approve, %{approved_by: approved_by}, ash_opts)
    |> Changeset.set_context(%{
      provenance_bank_transfer_writer?: true
    })
    |> Changeset.force_change_attribute(:approved_at, Keyword.fetch!(opts, :accepted_at))
    |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true))
  end

  def semantic_action(tenant, document, action, _canonical, payload, opts)
      when action in [:void, :delete] do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    document
    |> Changeset.for_update(:void, %{}, ash_opts)
    |> Changeset.set_context(%{
      provenance_bank_transfer_writer?: true
    })
    |> Changeset.force_change_attribute(:metadata, Map.get(payload, "metadata", %{}))
    |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true))
  end

  def semantic_action(_tenant, _document, :destroy, _canonical, _payload, _opts),
    do: {:error, :bank_transfer_physical_destroy_forbidden}

  def semantic_action(_tenant, _document, action, _canonical, _payload, _opts),
    do: {:error, {:bank_transfer_semantic_action_not_supported, action}}

  @impl true
  def effective_payload(input_payload, document) do
    persisted = get_document(document.tenant_id, document.id) || document

    input_payload
    |> Map.merge(document_payload(persisted))
    |> BankTransferCodec.normalize_payload()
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
      document_date: document.transfer_date,
      effective_date: document.transfer_date,
      occurred_at: document.transfer_date,
      recorded_at: Keyword.fetch!(opts, :accepted_at),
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
  def operation(%{"semantic_action" => "approve"}, _base), do: :patch
  def operation(%{"semantic_action" => "void"}, _base), do: :void
  def operation(%{"semantic_action" => "delete"}, _base), do: :tombstone
  def operation(_command, nil), do: :create
  def operation(_command, _base), do: :replace

  @impl true
  def enqueue_policies(version, tenant_id, opts) do
    Versioning.enqueue_policies(version, tenant_id, opts)
  end

  defp authenticate_entity_reads(tenant_id, payload) do
    payload = BankTransferCodec.normalize_payload(payload)

    with :ok <- validate_transfer_authority(payload),
         {:ok, accounts} <- account_reads(tenant_id, payload) do
      {:ok,
       %{
         "from_account" => Map.fetch!(accounts, Map.fetch!(payload, "from_account_id")),
         "to_account" => Map.fetch!(accounts, Map.fetch!(payload, "to_account_id")),
         "residual_account" =>
           if(payload["residual_account_id"],
             do: Map.fetch!(accounts, payload["residual_account_id"])
           ),
         "fx" => BankTransferCodec.fx_evidence(payload),
         "schema_version" => 1
       }}
    end
  end

  defp validate_transfer_authority(payload) do
    from_id = Map.get(payload, "from_account_id")
    to_id = Map.get(payload, "to_account_id")
    residual_id = Map.get(payload, "residual_account_id")
    source_currency = Map.get(payload, "currency")
    destination_currency = Map.get(payload, "destination_currency")

    with :ok <- validate_account_identifiers(from_id, to_id, residual_id),
         :ok <- validate_account_roles(from_id, to_id, residual_id),
         :ok <- validate_transfer_terms(payload) do
      if source_currency == destination_currency,
        do: validate_same_currency_authority(payload),
        else: validate_cross_currency_authority(payload)
    end
  end

  defp validate_account_identifiers(from_id, to_id, residual_id) do
    cond do
      Ecto.UUID.cast(from_id) == :error ->
        {:error, :bank_transfer_from_account_id_invalid}

      Ecto.UUID.cast(to_id) == :error ->
        {:error, :bank_transfer_to_account_id_invalid}

      residual_id not in [nil, ""] and Ecto.UUID.cast(residual_id) == :error ->
        {:error, :bank_transfer_residual_account_id_invalid}

      true ->
        :ok
    end
  end

  defp validate_account_roles(from_id, to_id, residual_id) do
    cond do
      from_id == to_id ->
        {:error, :bank_transfer_accounts_must_be_distinct}

      residual_id in [from_id, to_id] ->
        {:error, :bank_transfer_residual_account_must_be_distinct}

      true ->
        :ok
    end
  end

  defp validate_transfer_terms(payload) do
    cond do
      invalid_positive_decimal?(Map.get(payload, "amount")) ->
        {:error, :bank_transfer_amount_invalid}

      invalid_date?(Map.get(payload, "transfer_date")) ->
        {:error, :bank_transfer_transfer_date_invalid}

      true ->
        :ok
    end
  end

  defp validate_same_currency_authority(payload) do
    amount = decimal(Map.get(payload, "amount"))
    destination_amount = decimal(Map.get(payload, "destination_amount"))
    exchange_rate = decimal(Map.get(payload, "exchange_rate"))

    if (amount && destination_amount && exchange_rate &&
          Decimal.equal?(amount, destination_amount)) and
         Decimal.equal?(exchange_rate, 1) and
         Map.get(payload, "residual_account_id") in [nil, ""] and
         Map.get(payload, "residual_type") in [nil, ""] do
      :ok
    else
      {:error, :bank_transfer_same_currency_authority_invalid}
    end
  end

  defp validate_cross_currency_authority(payload) do
    cond do
      invalid_positive_decimal?(Map.get(payload, "destination_amount")) ->
        {:error, :bank_transfer_destination_amount_invalid}

      invalid_positive_decimal?(Map.get(payload, "exchange_rate")) ->
        {:error, :bank_transfer_exchange_rate_invalid}

      Map.get(payload, "residual_account_id") in [nil, ""] ->
        {:error, :bank_transfer_residual_account_id_required}

      Map.get(payload, "residual_type") not in ["fx", "fee"] ->
        {:error, :bank_transfer_residual_type_invalid}

      true ->
        :ok
    end
  end

  defp account_reads(tenant_id, payload) do
    account_ids =
      [payload["from_account_id"], payload["to_account_id"], payload["residual_account_id"]]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

    accounts =
      Account
      |> where([account], account.tenant_id == ^tenant_id and account.id in ^account_ids)
      |> order_by([account], asc: account.id)
      |> lock("FOR SHARE")
      |> Repo.all()

    if Enum.map(accounts, &to_string(&1.id)) == account_ids do
      {:ok, Map.new(accounts, &{to_string(&1.id), entity_read(&1)})}
    else
      {:error, :bank_transfer_account_dependency_invalid}
    end
  end

  defp validate_effective_authority(document, entity_reads) do
    payload = document |> document_payload() |> BankTransferCodec.normalize_payload()

    cond do
      entity_reads["from_account"]["id"] != payload["from_account_id"] ->
        {:error, :bank_transfer_from_account_dependency_changed}

      entity_reads["to_account"]["id"] != payload["to_account_id"] ->
        {:error, :bank_transfer_to_account_dependency_changed}

      account_id(entity_reads["residual_account"]) != payload["residual_account_id"] ->
        {:error, :bank_transfer_residual_account_dependency_changed}

      entity_reads["fx"] != BankTransferCodec.fx_evidence(payload) ->
        {:error, :bank_transfer_fx_dependency_changed}

      true ->
        :ok
    end
  end

  defp dependencies(hook_execution, entity_reads) do
    %{
      "hook_execution" => hook_execution,
      "entity_reads" => entity_reads,
      "dependency_digest" =>
        Digest.component("bank-transfer-dependencies", %{
          "entity_reads" => entity_reads,
          "hook_execution" => hook_execution
        })
    }
  end

  defp document_payload(document) do
    %{
      "source_id" => document.source_id,
      "source_system" => document.source_system,
      "connection_id" => document.connection_id,
      "subsidiary_id" => document.subsidiary_id,
      "transfer_number" => document.transfer_number,
      "amount" => document.amount,
      "currency" => document.currency,
      "destination_amount" => document.destination_amount,
      "destination_currency" => document.destination_currency,
      "exchange_rate" => document.exchange_rate,
      "residual_account_id" => document.residual_account_id,
      "residual_type" => document.residual_type,
      "transfer_date" => document.transfer_date,
      "memo" => document.memo,
      "from_account_id" => document.from_account_id,
      "to_account_id" => document.to_account_id,
      "status" => atom_string(document.status),
      "approved_at" => document.approved_at,
      "approved_by" => document.approved_by,
      "dimensions" => %{},
      "metadata" => document.metadata || %{}
    }
  end

  defp entity_read(account) do
    %{
      "connection_id" => account.connection_id && to_string(account.connection_id),
      "entity" => "account",
      "id" => to_string(account.id),
      "reference" => to_string(account.id),
      "source_id" => account.source_id,
      "source_system" => account.source_system,
      "tenant_id" => to_string(account.tenant_id)
    }
  end

  defp account_id(nil), do: nil
  defp account_id(read), do: read["id"]

  defp invalid_positive_decimal?(value) do
    case Decimal.cast(value) do
      {:ok, decimal} ->
        Decimal.nan?(decimal) or Decimal.inf?(decimal) or Decimal.compare(decimal, 0) != :gt

      :error ->
        true
    end
  end

  defp invalid_date?(value) when is_binary(value),
    do: match?({:error, _reason}, Date.from_iso8601(value))

  defp invalid_date?(_value), do: true

  defp decimal(value) do
    case Decimal.cast(value) do
      {:ok, decimal} -> decimal
      :error -> nil
    end
  end

  defp locator_connection(query, nil),
    do: where(query, [transfer], is_nil(transfer.connection_id))

  defp locator_connection(query, connection_id),
    do: where(query, [transfer], transfer.connection_id == ^connection_id)

  defp ash_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp ash_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  defp atom_string(nil), do: nil
  defp atom_string(value) when is_atom(value), do: Atom.to_string(value)
  defp atom_string(value), do: value
end
