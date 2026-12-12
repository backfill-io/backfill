# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Documents.Versioning do
  @moduledoc """
  Shared logic for creating a `CanonicalVersion` and enqueuing
  `RunPoliciesWorker`.

  Consolidates the version-creation boilerplate that was duplicated across
  LiveViews and resource modules.

  ## Usage

      # Generic (auto-builds payload from struct fields):
      Versioning.create_version_and_enqueue(record, "finance.invoice", tenant_id)

      # With a pre-built payload (for documents with line items):
      Versioning.create_version_and_enqueue(record, "finance.expense", tenant_id,
        payload_map: ExpenseStruct.to_map(canonical),
        parent_version_id: parent_id,
        actor: actor)
  """

  alias Backfill.Documents.Hash
  alias Backfill.Documents.LinesPersistence
  alias Backfill.Domains.Document
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Workers.RunPoliciesWorker

  require Logger

  @doc """
  Creates a `CanonicalVersion` for the given record and enqueues
  `RunPoliciesWorker` to evaluate policies against it.

  Returns `{:ok, version}` or `{:error, reason}`.

  ## Options

    * `:payload_map` — pre-built payload map. When omitted, a generic
      payload is built by dumping the record's fields.
    * `:parent_version_id` — ID of the parent version. When omitted,
      the latest version is looked up automatically.
    * `:actor` — Ash actor for authorization on the version create.
    * `:canonical` — pre-built canonical metadata map. When omitted,
      metadata is inferred from the record.
    * `:canonical_content_hash` — origin-blind business-content digest for
      provenance-backed occurrences. Legacy writers leave this unset.
    * `:canonical_content_hash_version` — codec version paired with
      `:canonical_content_hash`.
    * `:mutation_id` — pre-generated authoritative mutation occurrence ID. When
      present, creation uses the non-upserting occurrence action.
    * `:version_id` — pre-generated version UUID paired with `:mutation_id`.
    * `:legacy_event_claim_digest` — pre-generated, domain-separated event
      identity for an explicitly unsupported pre-enforcement legacy occurrence.
    * `:legacy_intent_digest` — stable accepted intent paired with
      `:legacy_event_claim_digest`.
    * `:provenance_coverage_reason` — bounded machine reason for the unsupported
      legacy occurrence.
    * `:transition_baseline?` — creates exact non-root transition evidence for a
      pre-provenance document without inventing an event, actor, or cause.
    * `:version_type` — version type atom (e.g. `:correction`). When
      omitted, the action infers the type automatically.
    * `:policy_enqueue_fun` — optional function used to enqueue policies.
      Defaults to `RunPoliciesWorker.enqueue/2`.
  """
  @spec create_version_and_enqueue(struct(), String.t(), String.t(), keyword()) ::
          {:ok, CanonicalVersion.t()} | {:error, term()}
  def create_version_and_enqueue(record, document_type, tenant_id, opts \\ []) do
    case create_version(record, document_type, tenant_id, opts) do
      {:ok, version} ->
        enqueue_policies(version, tenant_id, opts)

      error ->
        error
    end
  end

  @doc """
  Creates a *correction* version for an already-persisted document and enqueues
  policy re-evaluation, carrying forward the prior version's canonical payload
  and line items.

  Use this for post-creation mutations (update / confirm / mark-paid) instead of
  `create_version_and_enqueue/4`. The plain helper falls back to
  `build_default_payload/2`, which rebuilds the payload from the persisted struct
  and therefore **cannot** reconstruct line items (a `has_many :lines` is either
  unloaded or a list of structs). Because the policy engine builds journal-entry
  lines from `version.payload["lines"]` and reads back the latest version's
  `DocumentLine` rows, a line-less correction version would post an empty/incorrect
  journal entry and make the document's lines vanish from subsequent reads.

  This helper instead:
    1. bases the new payload on the latest prior version's payload (preserving
       `lines`, tax, discount, and other nested canonical data), overlaying the
       mutated document's scalar/header fields; and
    2. copies the prior version's `DocumentLine` rows onto the new version.

  Accepts the same options as `create_version_and_enqueue/4`.
  """
  @spec create_correction_version_and_enqueue(struct(), String.t(), String.t(), keyword()) ::
          {:ok, CanonicalVersion.t()} | {:error, term()}
  def create_correction_version_and_enqueue(record, document_type, tenant_id, opts \\ []) do
    opts =
      Keyword.put_new_lazy(opts, :payload_map, fn ->
        correction_payload(record, document_type, tenant_id)
      end)

    with {:ok, version} <- create_version(record, document_type, tenant_id, opts),
         {:ok, _lines} <-
           LinesPersistence.copy_lines_to_version(record.id, version.id, tenant_id) do
      enqueue_policies(version, tenant_id, opts)
    end
  end

  # Build a faithful correction payload: start from the prior version's payload
  # (which has the full canonical incl. line items) and overlay the mutated
  # record's scalar fields. `build_default_payload/2` only yields scalars (it
  # drops associations), so merging it onto the parent keeps `lines` intact while
  # reflecting header/status changes. We drop a stray `lines` key defensively in
  # case the caller passed a record with loaded line structs.
  defp correction_payload(record, document_type, tenant_id) do
    scalar = record |> build_default_payload(document_type) |> Map.drop(["lines"])

    case latest_version_payload(record.id, tenant_id) do
      payload when is_map(payload) -> Map.merge(payload, scalar)
      _ -> build_default_payload(record, document_type)
    end
  end

  defp latest_version_payload(document_id, tenant_id) do
    case Document.get_latest_document_version(document_id, tenant: tenant_id) do
      {:ok, %{payload: payload}} -> payload
      _ -> nil
    end
  end

  @doc """
  Creates a `CanonicalVersion` without enqueueing the policy worker.

  Use this when version creation and worker enqueueing must be separate
  steps (e.g. in Ash Reactors or Stripe workflows). Call
  `enqueue_policies/3` separately afterward.

  Accepts the same options as `create_version_and_enqueue/4`.
  """
  @spec create_version(struct(), String.t(), String.t(), keyword()) ::
          {:ok, CanonicalVersion.t()} | {:error, term()}
  def create_version(record, document_type, tenant_id, opts \\ []) do
    payload_map = Keyword.get(opts, :payload_map) || build_default_payload(record, document_type)
    payload_hash = Hash.compute_hash(payload_map)
    actor = Keyword.get(opts, :actor)
    canonical = Keyword.get(opts, :canonical)
    canonical_content_hash = Keyword.get(opts, :canonical_content_hash)
    canonical_content_hash_version = Keyword.get(opts, :canonical_content_hash_version)
    mutation_id = Keyword.get(opts, :mutation_id)
    legacy_event_claim_digest = Keyword.get(opts, :legacy_event_claim_digest)
    legacy_intent_digest = Keyword.get(opts, :legacy_intent_digest)
    provenance_coverage_reason = Keyword.get(opts, :provenance_coverage_reason)
    transition_baseline? = Keyword.get(opts, :transition_baseline?, false)
    version_id = Keyword.get(opts, :version_id) || Ecto.UUID.generate()
    version_type = Keyword.get(opts, :version_type)

    parent_version_id =
      Keyword.get_lazy(opts, :parent_version_id, fn ->
        find_parent_version(record.id, tenant_id)
      end)

    canonical_metadata = canonical || build_canonical_metadata(record, payload_map)

    create_opts =
      [tenant: tenant_id]
      |> maybe_put(:actor, actor)

    attrs =
      %{
        tenant_id: tenant_id,
        document_id: record.id,
        document_type: document_type,
        canonical: canonical_metadata,
        payload_map: payload_map,
        payload_hash: payload_hash,
        canonical_content_hash: canonical_content_hash,
        canonical_content_hash_version: canonical_content_hash_version,
        parent_version_id: parent_version_id
      }
      |> maybe_put_map(:version_type, version_type)
      |> maybe_put_map(:mutation_id, mutation_id)
      |> maybe_put_map(:legacy_event_claim_digest, legacy_event_claim_digest)
      |> maybe_put_map(:legacy_intent_digest, legacy_intent_digest)
      |> maybe_put_map(:provenance_coverage_reason, provenance_coverage_reason)
      |> maybe_put_version_id(
        mutation_id,
        legacy_event_claim_digest,
        transition_baseline?,
        version_id
      )

    action = version_create_action(mutation_id, legacy_event_claim_digest, transition_baseline?)

    case CanonicalVersion
         |> Ash.Changeset.for_create(
           action,
           attrs,
           create_opts
         )
         |> Ash.create(create_opts) do
      {:ok, version} ->
        {:ok, version}

      {:error, reason} ->
        Logger.warning("Failed to create canonical version",
          document_id: record.id,
          document_type: document_type,
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  @doc """
  Enqueues policy execution for a persisted canonical version.

  Returns `{:ok, version}` when the enqueue succeeds and `{:error, reason}`
  when Oban rejects the job. The version is already persisted at this point, so
  enqueue failures are logged and propagated to the caller.
  """
  @spec enqueue_policies(CanonicalVersion.t(), String.t(), keyword()) ::
          {:ok, CanonicalVersion.t()} | {:error, term()}
  def enqueue_policies(version, tenant_id, opts \\ []) do
    enqueue_fun = Keyword.get(opts, :policy_enqueue_fun, &RunPoliciesWorker.enqueue/2)

    case enqueue_fun.(version, tenant_id) do
      {:ok, _job} ->
        {:ok, version}

      {:error, reason} ->
        Logger.error("Failed to enqueue RunPoliciesWorker",
          tenant_id: tenant_id,
          version_id: version.id,
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------------
  # Internal helpers
  # ---------------------------------------------------------------------------

  @doc false
  def build_default_payload(record, document_type) do
    base = %{"document_type" => document_type}

    record
    |> Map.from_struct()
    |> Map.drop([
      :__meta__,
      :__metadata__,
      :tenant_id,
      :inserted_at,
      :updated_at,
      :calculations,
      :aggregates
    ])
    |> Enum.reject(fn {_k, v} ->
      is_struct(v) and not is_struct(v, Decimal) and not is_struct(v, Date)
    end)
    |> Enum.into(base, fn {k, v} -> {to_string(k), stringify_value(v)} end)
    |> maybe_put_invoice_due_at(document_type)
  end

  defp maybe_put_invoice_due_at(payload, document_type)
       when document_type in ["invoice", "finance.invoice"] do
    case invoice_due_at(Map.get(payload, "due_date")) do
      nil -> payload
      due_at -> Map.put(payload, "due_at", due_at)
    end
  end

  defp maybe_put_invoice_due_at(payload, _document_type), do: payload

  defp invoice_due_at(%Date{} = due_date) do
    due_date
    |> DateTime.new!(~T[00:00:00], "Etc/UTC")
    |> DateTime.to_iso8601()
  end

  defp invoice_due_at(due_date) when is_binary(due_date) do
    case Date.from_iso8601(due_date) do
      {:ok, date} -> invoice_due_at(date)
      {:error, _reason} -> nil
    end
  end

  defp invoice_due_at(_due_date), do: nil

  defp stringify_value(nil), do: nil
  defp stringify_value(%Decimal{} = d), do: Decimal.to_string(d)
  defp stringify_value(%Date{} = d), do: Date.to_iso8601(d)
  defp stringify_value(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp stringify_value(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp stringify_value(v) when is_binary(v), do: v
  defp stringify_value(v) when is_atom(v), do: to_string(v)
  defp stringify_value(v) when is_number(v), do: to_string(v)
  defp stringify_value(v) when is_map(v), do: v
  defp stringify_value(v) when is_list(v), do: v
  defp stringify_value(v), do: to_string(v)

  defp extract_date(record) do
    [
      :document_date,
      :occurred_at,
      :expense_date,
      :receipt_date,
      :bill_date,
      :credit_date,
      :refund_date,
      :payment_date,
      :deposit_date,
      :issued_at,
      :transfer_date
    ]
    |> Enum.find_value(fn field ->
      Map.get(record, field) || Map.get(record, Atom.to_string(field))
    end)
  end

  defp build_canonical_metadata(record, payload_map) do
    total_amount = payload_map["total_amount"] || payload_map["amount"]
    document_date = extract_date(record) || extract_date(payload_map)

    effective_date =
      Map.get(record, :effective_date) || Map.get(record, "effective_date") ||
        Map.get(payload_map, :effective_date) || Map.get(payload_map, "effective_date") ||
        document_date

    accounting_date = document_date || effective_date

    %{
      document_date: document_date || effective_date,
      effective_date: effective_date,
      occurred_at: accounting_date,
      recorded_at: accounting_date,
      total_amount: total_amount,
      currency: Map.get(record, :currency, "USD"),
      source_system: Map.get(record, :source_system),
      external_id: Map.get(record, :source_id)
    }
  end

  defp find_parent_version(document_id, tenant_id) do
    case Document.get_latest_document_version(document_id, tenant: tenant_id) do
      {:ok, v} -> v.id
      _ -> nil
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp maybe_put_version_id(attrs, nil, nil, false, _version_id), do: attrs

  defp maybe_put_version_id(attrs, _mutation_id, _legacy_digest, _transition?, version_id),
    do: Map.put(attrs, :id, version_id)

  defp version_create_action(mutation_id, _legacy_digest, _transition?)
       when not is_nil(mutation_id),
       do: :create_occurrence

  defp version_create_action(nil, legacy_digest, _transition?) when not is_nil(legacy_digest),
    do: :create_legacy_unsupported

  defp version_create_action(nil, nil, true), do: :create_transition_baseline
  defp version_create_action(nil, nil, false), do: :create_from_canonical

  defp maybe_put_map(map, _key, nil), do: map
  defp maybe_put_map(map, key, value), do: Map.put(map, key, value)
end
