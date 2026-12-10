# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.Adapters.VendorCredit do
  @moduledoc """
  VendorCredit persistence and dependency authentication for the shared writer.

  The adapter owns the VendorCredit root. Authenticated application commands
  compose it with `VendorCreditApplication`; connector and reconciliation effects
  remain truthfully outside that ordinary-user companion.
  """

  import Ecto.Query

  alias Ash.Changeset
  alias Backfill.Addresses.Snapshot
  alias Backfill.Documents.{LinesPersistence, Versioning}
  alias Backfill.Domains.Procurement
  alias Backfill.Inbound.Finance.ReactorHelpers
  alias Backfill.Platform.EntitySerializer
  alias Backfill.Provenance.Codecs.VendorCredit, as: VendorCreditCodec

  alias Backfill.Provenance.{
    Digest,
    InvoiceLineIdentity,
    NativeDependencyEvidence,
    ResourceWriter
  }

  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, Vendor, VendorCredit}

  @behaviour Backfill.Provenance.ResourceAdapter

  @document_type "finance.vendor_credit"
  @semantic_actions VendorCreditCodec.semantic_actions()

  @persisted_fields ~w(
    document_number subsidiary_id description vendor_name currency total_amount subtotal
    tax_amount discount_amount document_date effective_date credit_date metadata billing_address
    shipping_address billing_state billing_country_code
  )a

  # Corrections cannot rewrite immutable address snapshots or reconciled rollups.
  @preserved_correction_fields ~w(
    subtotal tax_amount discount_amount billing_address shipping_address billing_state
    billing_country_code
  )a

  @impl true
  def resource, do: VendorCredit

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
      VendorCredit
      |> where(
        [memo],
        memo.tenant_id == ^tenant_id and memo.source_system == ^locator["source_system"] and
          memo.source_id == ^locator["source_id"]
      )
      |> locator_connection(locator["connection_id"])

    case Repo.all(query) do
      [] -> nil
      [memo] -> memo
      _duplicates -> raise ArgumentError, "vendor_credit target locator is ambiguous"
    end
  end

  @impl true
  def get_document(tenant_id, document_id) do
    Procurement.get_canonical_vendor_credit!(document_id,
      tenant: tenant_id,
      authorize?: false,
      not_found_error?: false
    )
  end

  @impl true
  def prepare_dependencies(tenant, opts) do
    with {:ok, payload} <- Keyword.fetch(opts, :provenance_payload),
         payload = VendorCreditCodec.normalize_payload(payload),
         {:ok, hook_plan} <- prepare_native_attestation(opts),
         {:ok, vendor} <- vendor_read(tenant.id, payload),
         {:ok, accounts} <- account_reads(tenant.id, payload) do
      {:ok,
       %{
         accounts: accounts,
         vendor: vendor,
         hook_plan: hook_plan,
         input_payload: payload,
         tenant_id: tenant.id
       }}
    else
      :error -> {:error, :vendor_credit_dependency_payload_missing}
      {:error, _reason} = error -> error
    end
  end

  @impl true
  def effective_dependencies(document, plan) do
    effective_payload =
      plan.input_payload
      |> VendorCreditCodec.normalize_payload()

    hook_execution = plan.hook_plan

    with {:ok, accounts} <- account_reads(plan.tenant_id, effective_payload),
         {:ok, vendor} <- effective_vendor_read(plan.tenant_id, document, plan.vendor),
         :ok <- validate_effective_accounts(effective_payload, accounts) do
      entity_reads = %{
        "accounts" => accounts,
        "vendor" => vendor,
        "schema_version" => 1
      }

      application_projection = application_projection(document)

      dependencies = %{
        "application_projection" => application_projection,
        "entity_reads" => entity_reads,
        "hook_execution" => hook_execution
      }

      {:ok,
       Map.put(
         dependencies,
         "dependency_digest",
         Digest.component("vendor-credit-dependencies", dependencies)
       )}
    end
  end

  @impl true
  def rejected_dependencies(plan, reason) do
    hook_execution = NativeDependencyEvidence.reject(plan.hook_plan, reason)

    entity_reads = %{
      "accounts" => plan.accounts,
      "vendor" => plan.vendor && Map.drop(plan.vendor, ["address_snapshot"]),
      "schema_version" => 1
    }

    application_projection = application_projection_from_payload(plan.input_payload)

    dependencies = %{
      "application_projection" => application_projection,
      "entity_reads" => entity_reads,
      "hook_execution" => hook_execution
    }

    Map.put(
      dependencies,
      "dependency_digest",
      Digest.component("vendor-credit-dependencies", dependencies)
    )
  end

  @impl true
  def create_document(tenant, _canonical, payload_map, opts) do
    payload_map = persistence_payload(payload_map, opts)
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    attrs = %{
      tenant_id: tenant.id,
      connection_id: Map.get(payload_map, "connection_id"),
      source_system: Map.get(payload_map, "source_system"),
      source_id: Map.get(payload_map, "source_id"),
      document_number: Map.get(payload_map, "document_number"),
      subsidiary_id: Map.get(payload_map, "subsidiary_id"),
      description: Map.get(payload_map, "description"),
      vendor_name: Map.get(payload_map, "vendor_name"),
      vendor_id: Map.get(payload_map, "vendor_id"),
      status: Map.get(payload_map, "status"),
      approval_status: Map.get(payload_map, "approval_status"),
      currency: Map.get(payload_map, "currency"),
      total_amount: Map.get(payload_map, "total_amount"),
      subtotal: Map.get(payload_map, "subtotal"),
      tax_amount: Map.get(payload_map, "tax_amount"),
      discount_amount: Map.get(payload_map, "discount_amount"),
      document_date: Map.get(payload_map, "document_date"),
      effective_date: Map.get(payload_map, "effective_date"),
      credit_date: Map.get(payload_map, "credit_date"),
      metadata: Map.get(payload_map, "metadata"),
      billing_address: Map.get(payload_map, "billing_address"),
      shipping_address: Map.get(payload_map, "shipping_address"),
      billing_state: Map.get(payload_map, "billing_state"),
      billing_country_code: Map.get(payload_map, "billing_country_code")
    }

    ResourceWriter.create_adapter_document(
      VendorCredit,
      :ingest,
      attrs,
      ash_opts,
      fn changeset ->
        changeset
        |> Changeset.set_context(%{
          provenance_vendor_credit_writer?: true
        })
        |> force_application_projection(payload_map)
      end
    )
  end

  @impl true
  def update_document(tenant, document, _canonical, payload_map, opts) do
    case lock_document(tenant.id, document.id) do
      %VendorCredit{} = locked ->
        update_locked_document(tenant, locked, payload_map, opts)

      nil ->
        {:error, :vendor_credit_update_target_missing}
    end
  end

  defp update_locked_document(tenant, document, payload_map, opts) do
    payload_map = persistence_payload(payload_map, opts)
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    attrs =
      @persisted_fields
      |> Map.new(fn field ->
        {field, persisted_field_value(document, payload_map, field, opts)}
      end)
      |> Map.put(:approval_status, approval_status(payload_map, document.approval_status))
      |> Map.put(:vendor_id, Map.get(payload_map, "vendor_id"))

    changeset =
      document
      |> Changeset.for_update(:update, attrs, ash_opts)
      |> Changeset.set_context(%{
        provenance_vendor_credit_writer?: true
      })

    with {:ok, changeset} <- preserve_application_projection(changeset, document) do
      Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
    end
  end

  @impl true
  def semantic_action(tenant, document, action, _canonical, payload, opts)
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

        :update_application_balance ->
          {:update_application_balance, %{amount_applied: Map.get(payload, "amount_applied")}}
      end

    action_context = %{
      provenance_vendor_credit_writer?: true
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
      |> maybe_force_application_projection(action, payload)

    Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
  end

  def semantic_action(_tenant, _document, :destroy, _canonical, _payload, _opts),
    do: {:error, :vendor_credit_physical_destroy_forbidden}

  def semantic_action(
        _tenant,
        _document,
        :refresh_ingest_application_balance,
        _canonical,
        _payload,
        _opts
      ),
      do: {:error, :vendor_credit_application_edge_authority_required}

  def semantic_action(_tenant, _document, action, _canonical, _payload, _opts),
    do: {:error, {:vendor_credit_semantic_action_not_supported, action}}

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
      "description" => persisted.description,
      "vendor_name" => persisted.vendor_name,
      "vendor_id" => persisted.vendor_id,
      "approval_status" => atom_string(persisted.approval_status),
      "application_status" => atom_string(persisted.application_status),
      "status" =>
        if(persisted.approval_status == :void,
          do: "void",
          else: atom_string(persisted.application_status)
        ),
      "submitted_at" => persisted.submitted_at,
      "approved_at" => persisted.approved_at,
      "approved_by" => persisted.approved_by,
      "currency" => persisted.currency,
      "total_amount" => persisted.total_amount,
      "subtotal" => persisted.subtotal,
      "tax_amount" => persisted.tax_amount,
      "discount_amount" => persisted.discount_amount,
      "amount_applied" => persisted.amount_applied || Decimal.new(0),
      "amount_remaining" =>
        persisted.amount_remaining ||
          Decimal.sub(persisted.total_amount, persisted.amount_applied || Decimal.new(0)),
      "document_date" => persisted.document_date,
      "effective_date" => persisted.effective_date,
      "credit_date" => persisted.credit_date,
      "metadata" => persisted.metadata || %{},
      "billing_address" => persisted.billing_address,
      "shipping_address" => persisted.shipping_address,
      "billing_state" => persisted.billing_state,
      "billing_country_code" => persisted.billing_country_code
    })
    |> VendorCreditCodec.normalize_payload()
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
      occurred_at: document.credit_date,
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
  def operation(%{"semantic_action" => "update_application_balance"}, _base), do: :patch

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

    NativeDependencyEvidence.attest("VendorCredit", action_type, hook_opts)
  end

  defp vendor_read(_tenant_id, %{"vendor_id" => reference}) when reference in [nil, ""],
    do: {:ok, nil}

  defp vendor_read(tenant_id, payload) do
    reference = Map.get(payload, "vendor_id")

    if reference in [nil, ""] do
      {:ok, nil}
    else
      query =
        if Ecto.UUID.cast(reference) != :error do
          where(
            Vendor,
            [vendor],
            vendor.tenant_id == ^tenant_id and vendor.id == ^reference
          )
        else
          source_system = Map.get(payload, "source_system")
          connection_id = Map.get(payload, "connection_id")

          Vendor
          |> where(
            [vendor],
            vendor.tenant_id == ^tenant_id and
              vendor.source_system == ^source_system and
              vendor.source_id == ^reference
          )
          |> dependency_connection(connection_id)
        end

      query
      |> lock("FOR SHARE")
      |> Repo.all()
      |> case do
        [vendor] ->
          snapshot = Snapshot.attrs_for(tenant_id, "vendor", vendor.id)

          {:ok,
           vendor |> entity_read("vendor", reference) |> Map.put("address_snapshot", snapshot)}

        [] ->
          {:error, :vendor_credit_vendor_dependency_missing}

        _duplicates ->
          {:error, :vendor_credit_vendor_dependency_ambiguous}
      end
    end
  end

  defp effective_vendor_read(_tenant_id, %{vendor_id: nil}, _prepared), do: {:ok, nil}

  defp effective_vendor_read(tenant_id, %{vendor_id: vendor_id}, prepared) do
    Vendor
    |> where(
      [vendor],
      vendor.tenant_id == ^tenant_id and vendor.id == ^vendor_id
    )
    |> lock("FOR SHARE")
    |> Repo.all()
    |> case do
      [vendor] ->
        reference = prepared && prepared["reference"]
        {:ok, entity_read(vendor, "vendor", reference)}

      [] ->
        {:error, :vendor_credit_vendor_dependency_changed}

      _duplicates ->
        {:error, :vendor_credit_vendor_dependency_ambiguous}
    end
  end

  defp account_reads(tenant_id, payload) do
    account_ids =
      payload
      |> Map.get("lines", [])
      |> Enum.map(&Map.get(&1, "account_id"))
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map(&normalize_uuid_reference/1)
      |> Enum.uniq()
      |> Enum.sort()

    cond do
      Enum.any?(account_ids, &(Ecto.UUID.cast(&1) == :error)) ->
        {:error, :vendor_credit_account_id_invalid}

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
          {:error, :vendor_credit_account_dependency_invalid}
        end
    end
  end

  defp validate_effective_accounts(payload, accounts) do
    authenticated = MapSet.new(accounts, & &1["id"])

    valid? =
      payload
      |> Map.get("lines", [])
      |> Enum.all?(fn line ->
        case Map.get(line, "account_id") do
          account_id when account_id in [nil, ""] -> true
          account_id -> MapSet.member?(authenticated, account_id)
        end
      end)

    if valid?, do: :ok, else: {:error, :vendor_credit_account_dependency_changed}
  end

  defp application_projection(document) do
    %{
      "amount_applied" => decimal_string(document.amount_applied || Decimal.new(0)),
      "amount_remaining" =>
        decimal_string(
          document.amount_remaining ||
            Decimal.sub(document.total_amount, document.amount_applied || Decimal.new(0))
        ),
      "application_status" => atom_string(document.application_status),
      "edge_authority" => "not_claimed",
      "schema_version" => 1
    }
  end

  defp application_projection_from_payload(payload) do
    total = decimal(Map.get(payload, "total_amount")) || Decimal.new(0)
    applied = decimal(Map.get(payload, "amount_applied")) || Decimal.new(0)
    remaining = decimal(Map.get(payload, "amount_remaining")) || Decimal.sub(total, applied)

    %{
      "amount_applied" => decimal_string(applied),
      "amount_remaining" => decimal_string(remaining),
      "application_status" =>
        Map.get(payload, "application_status") ||
          atom_string(application_status(nil, applied, remaining)),
      "edge_authority" => "not_claimed",
      "schema_version" => 1
    }
  end

  defp persistence_payload(payload_map, opts) do
    dependencies = Keyword.fetch!(opts, :authenticated_dependency_context)
    vendor = dependencies.vendor
    payload = VendorCreditCodec.normalize_payload(payload_map)

    payload =
      if vendor,
        do: Map.put(payload, "vendor_id", vendor["id"]),
        else: payload

    snapshot = vendor && vendor["address_snapshot"]

    if is_map(snapshot) and map_size(snapshot) > 0 and
         Keyword.get(opts, :command_action) != :update do
      Enum.reduce(snapshot, payload, fn {key, value}, acc ->
        Map.put(acc, Atom.to_string(key), value)
      end)
    else
      payload
    end
  end

  defp force_application_projection(changeset, payload) do
    total = decimal(Map.get(payload, "total_amount")) || Decimal.new(0)
    applied = decimal(Map.get(payload, "amount_applied")) || Decimal.new(0)
    remaining = decimal(Map.get(payload, "amount_remaining")) || Decimal.sub(total, applied)

    changeset
    |> Changeset.force_change_attribute(:amount_applied, applied)
    |> Changeset.force_change_attribute(:amount_remaining, remaining)
    |> Changeset.force_change_attribute(
      :application_status,
      Map.get(payload, "application_status") |> application_status(applied, remaining)
    )
  end

  defp preserve_application_projection(changeset, document) do
    total = Changeset.get_attribute(changeset, :total_amount) || Decimal.new(0)
    applied = document.amount_applied || Decimal.new(0)
    remaining = Decimal.sub(total, applied)

    if Decimal.negative?(remaining) do
      {:error, :vendor_credit_total_below_live_application}
    else
      status =
        cond do
          Decimal.equal?(remaining, 0) -> :applied
          Decimal.positive?(applied) -> :partially_applied
          true -> :open
        end

      {:ok,
       changeset
       |> Changeset.force_change_attribute(:amount_applied, applied)
       |> Changeset.force_change_attribute(:amount_remaining, remaining)
       |> Changeset.force_change_attribute(:application_status, status)}
    end
  end

  defp lock_document(tenant_id, document_id) do
    VendorCredit
    |> where(
      [memo],
      memo.tenant_id == ^tenant_id and memo.id == ^document_id
    )
    |> lock("FOR UPDATE")
    |> Repo.one()
  end

  defp approval_status(payload, current) do
    case Map.get(payload, "approval_status") do
      status when status in ~w(draft pending_approval approved rejected void) ->
        String.to_existing_atom(status)

      status when status in [:draft, :pending_approval, :approved, :rejected, :void] ->
        status

      _status ->
        current
    end
  end

  defp persisted_field_value(document, payload, field, opts) do
    value = Map.get(payload, Atom.to_string(field))

    if Keyword.get(opts, :command_action) == :update and
         field in @preserved_correction_fields do
      Map.get(document, field)
    else
      value
    end
  end

  defp application_status(status, _applied, _remaining)
       when status in [:open, :partially_applied, :applied],
       do: status

  defp application_status(status, _applied, _remaining)
       when status in ~w(open partially_applied applied),
       do: String.to_existing_atom(status)

  defp application_status(_status, applied, remaining) do
    cond do
      Decimal.compare(remaining, 0) in [:lt, :eq] -> :applied
      Decimal.compare(applied, 0) == :gt -> :partially_applied
      true -> :open
    end
  end

  defp maybe_force_accepted_time(changeset, :submit, accepted_at),
    do: Changeset.force_change_attribute(changeset, :submitted_at, accepted_at)

  defp maybe_force_accepted_time(changeset, :approve, accepted_at),
    do: Changeset.force_change_attribute(changeset, :approved_at, accepted_at)

  defp maybe_force_accepted_time(changeset, _action, _accepted_at), do: changeset

  defp maybe_force_application_projection(changeset, action, payload)
       when action in [:void, :delete],
       do: force_application_projection(changeset, payload)

  defp maybe_force_application_projection(changeset, _action, _payload), do: changeset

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
    do: where(query, [vendor], is_nil(vendor.connection_id))

  defp dependency_connection(query, connection_id),
    do: where(query, [vendor], vendor.connection_id == ^connection_id)

  defp ash_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp ash_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  defp atom_string(nil), do: nil
  defp atom_string(value) when is_atom(value), do: Atom.to_string(value)
  defp atom_string(value), do: value

  defp decimal(value) do
    case Decimal.cast(value) do
      {:ok, decimal} -> decimal
      :error -> nil
    end
  end

  defp decimal_string(value),
    do: value |> Decimal.normalize() |> Decimal.to_string(:normal)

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
