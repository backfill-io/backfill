# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.Adapters.Expense do
  @moduledoc """
  Expense-specific persistence operations used by the shared occurrence writer.
  """

  import Ecto.Query

  alias Ash.Changeset
  alias Backfill.Documents.{LinesPersistence, Versioning}
  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.ReactorHelpers
  alias Backfill.Platform.EntitySerializer
  alias Backfill.Provenance.NativeDependencyEvidence
  alias Backfill.Repo
  alias Backfill.Resources.Finance.Expense

  @behaviour Backfill.Provenance.ResourceAdapter

  @document_type "finance.expense"

  @impl true
  def resource, do: Expense

  @impl true
  def document_type, do: @document_type

  @impl true
  def normalize_canonical(%{line_items: line_items} = canonical) do
    %{canonical | line_items: Enum.map(line_items, &normalize_canonical_line_key/1)}
  end

  def normalize_canonical(canonical), do: canonical

  @impl true
  def locate_document(tenant_id, locator) do
    query =
      Expense
      |> where(
        [expense],
        expense.tenant_id == ^tenant_id and expense.source_system == ^locator["source_system"] and
          expense.source_id == ^locator["source_id"]
      )

    query =
      case locator["connection_id"] do
        nil -> where(query, [expense], is_nil(expense.connection_id))
        connection_id -> where(query, [expense], expense.connection_id == ^connection_id)
      end

    Repo.one(query)
  end

  @impl true
  def get_document(tenant_id, document_id) do
    Finance.get_expense!(document_id,
      tenant: tenant_id,
      authorize?: false,
      not_found_error?: false
    )
  end

  @impl true
  def prepare_dependencies(_tenant, opts) do
    case Keyword.get(opts, :semantic_action) do
      nil ->
        NativeDependencyEvidence.attest("Expense", :create)

      _semantic_action ->
        NativeDependencyEvidence.attest("Expense", :update, execution_surface: :not_hook_capable)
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
    persist_ingest(tenant, payload_map, :ingest_occurrence, opts)
  end

  @impl true
  def update_document(tenant, _document, _canonical, payload_map, opts) do
    persist_ingest(tenant, payload_map, :ingest, opts)
  end

  @impl true
  def semantic_action(tenant, document, action, _canonical, payload, opts)
      when action in [:submit, :approve, :reject, :void, :delete, :categorize] do
    actor = Keyword.fetch!(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)
    ash_action = if action == :delete, do: :void, else: action

    attrs =
      case action do
        :approve ->
          %{approved_by: ReactorHelpers.approval_actor_label(opts)}

        :categorize ->
          Map.take(payload, [
            "category",
            "expense_account_id",
            "expense_account_code",
            "payment_account_id"
          ])

        _action ->
          %{}
      end

    document
    |> Changeset.for_update(ash_action, attrs, ash_opts)
    |> Changeset.set_context(%{provenance_expense_writer?: true})
    |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true))
  end

  def semantic_action(_tenant, _document, action, _canonical, _payload, _opts),
    do: {:error, {:expense_semantic_action_not_supported, action}}

  @impl true
  def effective_payload(input_payload, document) do
    approval_status = document.approval_status |> Atom.to_string()

    input_payload
    |> Backfill.Provenance.Codecs.Expense.normalize_payload()
    |> Map.put("approval_status", approval_status)
    |> Map.put("status", approval_status)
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
      occurred_at: document.expense_date,
      expense_date: document.expense_date,
      status: document.approval_status,
      currency: document.currency,
      amount: document.amount,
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
    lines = Enum.map(canonical.line_items, &EntitySerializer.to_map/1)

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
      when action in ~w(submit approve reject),
      do: :patch

  def operation(%{"semantic_action" => "categorize"}, _base), do: :correct
  def operation(_command, nil), do: :create
  def operation(_command, _base), do: :replace

  @impl true
  def enqueue_policies(version, tenant_id, opts) do
    Versioning.enqueue_policies(version, tenant_id, opts)
  end

  defp persist_ingest(tenant, payload_map, action, opts) do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)
    args = %{tenant_id: tenant.id, canonical: payload_map}

    Expense
    |> Changeset.new()
    |> Changeset.set_arguments(args)
    |> Changeset.for_create(action, %{}, ash_opts)
    |> Ash.create(Keyword.put(ash_opts, :return_notifications?, true))
  end

  defp ash_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp ash_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  defp normalize_canonical_line_key(%{line_key: key} = line) when is_binary(key),
    do: %{line | line_key: String.trim(key)}

  defp normalize_canonical_line_key(line), do: line
end
