# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.Adapters.Invoice do
  @moduledoc """
  Invoice-specific persistence operations used by the shared occurrence writer.

  The accepted payload is projected from the persisted Invoice header after Ash
  casting, lifecycle changes, address snapshotting, and authenticated hooks.
  """

  import Ecto.Query

  alias Ash.Changeset
  alias Backfill.ApprovalSettings
  alias Backfill.Documents.{LinesPersistence, Versioning}
  alias Backfill.Domains.Finance
  alias Backfill.Finance.InvoiceIdentity
  alias Backfill.Inbound.Finance.ReactorHelpers
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Platform.EntitySerializer
  alias Backfill.Provenance.Codecs.Invoice, as: InvoiceCodec
  alias Backfill.Provenance.{InvoiceLineIdentity, NativeDependencyEvidence, SettlementValidation}
  alias Backfill.Repo
  alias Backfill.Resources.Finance.Invoice
  alias Backfill.Resources.Tenant

  @behaviour Backfill.Provenance.ResourceAdapter

  @document_type "finance.invoice"
  @semantic_actions InvoiceCodec.semantic_actions()
  @semantic_action_names Enum.map(@semantic_actions, &Atom.to_string/1)

  @impl true
  def resource, do: Invoice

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
      Invoice
      |> where(
        [invoice],
        invoice.tenant_id == ^tenant_id and invoice.source_system == ^locator["source_system"] and
          invoice.source_id == ^locator["source_id"]
      )

    query =
      case locator["connection_id"] do
        nil -> where(query, [invoice], is_nil(invoice.connection_id))
        connection_id -> where(query, [invoice], invoice.connection_id == ^connection_id)
      end

    Repo.one(query)
  end

  @impl true
  def get_document(tenant_id, document_id) do
    Finance.get_canonical_invoice!(document_id,
      tenant: tenant_id,
      authorize?: false,
      not_found_error?: false
    )
  end

  @impl true
  def prepare_dependencies(tenant, opts) do
    with :ok <- check_create_identity(tenant.id, opts),
         :ok <- SettlementValidation.lock_existing_target(Invoice, tenant.id, opts, :invoice_busy) do
      prepare_native_attestation(opts)
    end
  end

  # Replays return before this point. The writer already holds the source
  # locator lock, but two different source IDs can claim the same number.
  defp check_create_identity(tenant_id, opts) do
    if Backfill.BookkeepingAccess.active?(opts[:actor], :invoice_create) do
      payload = Keyword.fetch!(opts, :provenance_payload)
      number = payload["document_number"] || payload["id"]

      case InvoiceIdentity.check_available(tenant_id, number, payload["source_id"]) do
        :ok -> :ok
        {:error, :duplicate_invoice} -> {:error, %{type: :duplicate_invoice}}
      end
    else
      :ok
    end
  end

  defp prepare_native_attestation(opts) do
    case {Keyword.get(opts, :command_action), Keyword.get(opts, :semantic_action)} do
      {command_action, nil} when command_action in [nil, :create] ->
        NativeDependencyEvidence.attest("Invoice", :create)

      {:update, nil} ->
        NativeDependencyEvidence.attest("Invoice", :update)

      {_command_action, _semantic_action} ->
        NativeDependencyEvidence.attest("Invoice", :update, execution_surface: :not_hook_capable)
    end
  end

  @impl true
  def effective_dependencies(_document, plan) do
    {:ok, plan}
  end

  @impl true
  def rejected_dependencies(plan, reason), do: NativeDependencyEvidence.reject(plan, reason)

  @impl true
  def create_document(tenant, _canonical, payload_map, opts) do
    persist_ingest(tenant, payload_map, opts)
  end

  @impl true
  def update_document(tenant, document, _canonical, payload_map, opts) do
    payload_map =
      if is_nil(Map.get(payload_map, "issued_at")) and document.recorded_at,
        do: Map.put(payload_map, "issued_at", document.recorded_at),
        else: payload_map

    case Keyword.get(opts, :command_action) do
      :update -> persist_update(tenant, document, payload_map, opts)
      _legacy_or_resource_command -> persist_ingest(tenant, payload_map, opts)
    end
  end

  @impl true
  def semantic_action(tenant, document, action, _canonical, payload, opts)
      when action in @semantic_actions or action == :delete do
    with %Invoice{} = locked <- lock_document(tenant.id, document.id),
         :ok <- check_posting(locked, action, opts[:command_action]),
         :ok <- validate_live_action(locked, action, payload) do
      apply_semantic_action(tenant, locked, action, payload, opts)
    else
      nil -> {:error, :invoice_update_target_missing}
      {:error, _reason} = error -> error
    end
  end

  def semantic_action(_tenant, _document, action, _canonical, _payload, _opts),
    do: {:error, {:invoice_semantic_action_not_supported, action}}

  # Submission and approval in a combined post commit separately. Check both
  # transitions under the writer's locks. Replays bypass the live write.
  defp check_posting(invoice, action, command) when command == :post or action == :approve do
    settings =
      Repo.one!(
        from(t in Tenant,
          where: t.id == ^invoice.tenant_id,
          select: struct(t, [:approval_settings, :posting_mode, :books_closed_through]),
          lock: "FOR SHARE"
        )
      )

    with false <- command == :post and ApprovalSettings.requires_approval?(settings, "invoice"),
         :ok <- PeriodLock.require_open(settings, invoice.effective_date || invoice.document_date) do
      :ok
    else
      true -> {:error, {:posting_blocked, :invoice_separate_approval_required}}
      {:error, error} -> {:error, {:posting_blocked, error}}
    end
  end

  defp check_posting(_invoice, _action, _command), do: :ok

  defp apply_semantic_action(tenant, document, action, payload, opts) do
    actor = Keyword.fetch!(opts, :actor)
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

        :mark_paid ->
          {:mark_paid, %{}}

        :update_balance ->
          {:update_balance, %{amount_paid: Map.get(payload, "amount_paid")}}

        :delete ->
          {:void, %{}}
      end

    document
    |> Changeset.for_update(ash_action, attrs, ash_opts)
    |> Changeset.set_context(%{provenance_invoice_writer?: true})
    |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true))
  end

  @impl true
  def effective_payload(input_payload, document) do
    persisted = get_document(document.tenant_id, document.id) || document

    input_payload
    |> Map.merge(%{
      "document_number" => persisted.document_number,
      "subsidiary_id" => persisted.subsidiary_id,
      "customer_id" => persisted.customer_id,
      "approval_status" => atom_string(persisted.approval_status),
      "payment_status" => atom_string(persisted.payment_status),
      "status" => atom_string(persisted.approval_status),
      "submitted_at" => persisted.submitted_at,
      "approved_at" => persisted.approved_at,
      "approved_by" => persisted.approved_by,
      "currency" => persisted.currency,
      "total_amount" => persisted.total_amount,
      "issued_at" => persisted.recorded_at,
      "document_date" => persisted.document_date,
      "effective_date" => persisted.effective_date,
      "due_at" => persisted.due_date,
      "metadata" => persisted.metadata || %{},
      "subscription_id" => persisted.subscription_id,
      "billing_period_start" => persisted.period_start,
      "billing_period_end" => persisted.period_end,
      "subtotal" => persisted.subtotal,
      "tax_amount" => persisted.tax_amount,
      "tax_behavior" => persisted.tax_behavior,
      "tax_details" => persisted.tax_details || [],
      "discount_amount" => persisted.discount_amount,
      "discount_details" => persisted.discount_details || [],
      "balance_transaction_id" => persisted.balance_transaction_id,
      "fee_amount" => persisted.fee_amount,
      "net_amount" => persisted.net_amount,
      "shipping_amount" => persisted.shipping_amount,
      "shipping_details" => persisted.shipping_details || %{},
      "source_currency" => persisted.source_currency,
      "settlement_currency" => persisted.settlement_currency,
      "exchange_rate" => persisted.exchange_rate,
      "connected_account_id" => persisted.connected_account_id,
      "application_fee_amount" => persisted.application_fee_amount,
      "billing_address" => persisted.billing_address,
      "shipping_address" => persisted.shipping_address,
      "ship_method" => persisted.ship_method,
      "billing_state" => persisted.billing_state,
      "billing_country_code" => persisted.billing_country_code,
      "source_metadata" => persisted.source_metadata || %{},
      "amount_paid" => persisted.amount_paid,
      "balance_due" => persisted.balance_due
    })
    |> Map.update("customer", %{"id" => persisted.customer_id}, fn customer ->
      if is_map(customer), do: Map.put(customer, "id", persisted.customer_id), else: customer
    end)
    |> Backfill.Provenance.Codecs.Invoice.normalize_payload()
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
      occurred_at: document.recorded_at,
      issued_at: document.recorded_at,
      due_at: document.due_date,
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

  def operation(%{"semantic_action" => action}, _base)
      when action in @semantic_action_names,
      do: :patch

  def operation(_command, nil), do: :create
  def operation(_command, _base), do: :replace

  @impl true
  def enqueue_policies(version, tenant_id, opts) do
    Versioning.enqueue_policies(version, tenant_id, opts)
  end

  defp persist_ingest(tenant, payload_map, opts) do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)
    args = %{tenant_id: tenant.id, canonical: payload_map}

    Invoice
    |> Changeset.new()
    |> Changeset.set_arguments(args)
    |> Changeset.for_create(:ingest_invoice, %{}, ash_opts)
    |> Changeset.set_context(%{provenance_invoice_writer?: true})
    |> Ash.create(Keyword.put(ash_opts, :return_notifications?, true))
  end

  defp persist_update(tenant, document, payload_map, opts) do
    with %Invoice{} = locked <- lock_document(tenant.id, document.id),
         :ok <- SettlementValidation.replacement(locked, payload_map, :invoice_has_settlements) do
      update_locked_document(tenant, locked, payload_map, opts)
    else
      nil -> {:error, :invoice_update_target_missing}
      {:error, _reason} = error -> error
    end
  end

  defp update_locked_document(tenant, document, payload_map, opts) do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    changeset =
      document
      |> Changeset.for_update(
        :ingest_invoice_update,
        %{tenant_id: tenant.id, canonical: payload_map},
        ash_opts
      )
      |> Changeset.set_context(%{provenance_invoice_writer?: true})

    with {:ok, changeset} <-
           SettlementValidation.preserve_projection(
             changeset,
             document,
             :balance_due,
             :invoice_total_below_live_payment
           ) do
      Ash.update(changeset, Keyword.put(ash_opts, :return_notifications?, true))
    end
  end

  defp lock_document(tenant_id, document_id) do
    Invoice
    |> where([invoice], invoice.tenant_id == ^tenant_id and invoice.id == ^document_id)
    |> lock("FOR UPDATE")
    |> Repo.one()
  end

  defp validate_live_action(document, action, _payload) when action in [:void, :delete] do
    SettlementValidation.removable(document, :invoice_has_settlements)
  end

  defp validate_live_action(document, :update_balance, payload) do
    SettlementValidation.balance_change(
      document,
      Map.get(payload, "amount_paid"),
      :invoice_voided_payment_forbidden
    )
  end

  defp validate_live_action(_document, _action, _payload), do: :ok

  defp ash_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp ash_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  defp atom_string(nil), do: nil
  defp atom_string(value) when is_atom(value), do: Atom.to_string(value)
  defp atom_string(value), do: value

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
