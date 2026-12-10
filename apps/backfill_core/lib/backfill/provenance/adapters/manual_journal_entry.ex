# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.Adapters.ManualJournalEntry do
  @moduledoc """
  Shared-writer persistence boundary for authenticated manual JournalEntries.

  Policy, pipeline, recurring, connector, matcher, and system-adjustment journals
  are excluded by lineage. A reverse command owns the original journal root;
  its reversal entry and reciprocal original transition are committed together
  as derived effects of that command.
  """

  import Ecto.Query

  alias Ash.Changeset
  alias Backfill.Documents.{LinesPersistence, Versioning}
  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.{JournalEntryReversal, PeriodLock}
  alias Backfill.Provenance.Codecs.ManualJournalEntry, as: ManualJournalCodec

  alias Backfill.Provenance.{
    Digest,
    ManualJournalSourceEvidence,
    NativeDependencyEvidence,
    ResourceWriter,
    StoredIntegrity
  }

  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, JournalEntry}
  alias Backfill.Resources.Tenant
  alias Backfill.Webhooks
  alias Backfill.Webhooks.Events

  @behaviour Backfill.Provenance.ResourceAdapter

  @document_type "finance.manual_journal_entry"
  @semantic_actions ManualJournalCodec.semantic_actions()

  @impl true
  def resource, do: JournalEntry

  @impl true
  def document_type, do: @document_type

  @impl true
  def normalize_canonical(canonical), do: canonical

  @impl true
  def locate_document(tenant_id, locator) do
    query = JournalEntry |> where([entry], entry.tenant_id == ^tenant_id)

    query =
      case locator do
        %{"document_id" => document_id} ->
          where(query, [entry], entry.id == ^document_id)

        %{"source_system" => source_system, "source_id" => source_id} ->
          query
          |> where(
            [entry],
            entry.source_system == ^source_system and entry.source_id == ^source_id
          )
          |> locator_connection(locator["connection_id"])

        _unsupported ->
          where(query, [entry], false)
      end

    query = where(query, [entry], entry.lineage_kind == :manual_workflow)

    case Repo.all(query) do
      [] -> nil
      [entry] -> entry
      _duplicates -> raise ArgumentError, "manual journal target locator is ambiguous"
    end
  end

  @impl true
  def get_document(tenant_id, document_id) do
    Ledger.read_one_journal_entry!(document_id,
      tenant: tenant_id,
      authorize?: false,
      not_found_error?: false,
      query: [filter: [lineage_kind: :manual_workflow]]
    )
  end

  @impl true
  def prepare_dependencies(tenant, opts) do
    with {:ok, payload} <- Keyword.fetch(opts, :provenance_payload),
         payload = ManualJournalCodec.normalize_payload(payload),
         {:ok, hook_plan} <- prepare_native_attestation(opts),
         {:ok, accounts} <- account_reads(tenant.id, payload),
         {:ok, lifecycle} <- lifecycle_read(tenant.id, opts),
         {:ok, period} <- period_read(tenant.id, payload, opts),
         {:ok, source_evidence} <-
           ManualJournalSourceEvidence.authenticate(
             tenant.id,
             Keyword.get(opts, :source_evidence),
             payload
           ) do
      {:ok,
       %{
         accounts: accounts,
         hook_plan: hook_plan,
         input_payload: payload,
         lifecycle_read: lifecycle,
         period_read: period,
         source_evidence: source_evidence,
         tenant_id: tenant.id
       }}
    else
      :error -> {:error, :manual_journal_dependency_payload_missing}
      {:error, _reason} = error -> error
    end
  end

  @impl true
  def effective_dependencies(document, plan) do
    hook_execution = plan.hook_plan

    with {:ok, accounts} <-
           account_reads(plan.tenant_id, effective_payload(plan.input_payload, document)),
         true <- accounts == plan.accounts,
         {:ok, source_evidence} <-
           ManualJournalSourceEvidence.authenticate(
             plan.tenant_id,
             plan.source_evidence,
             plan.input_payload
           ),
         true <- source_evidence == plan.source_evidence do
      dependencies = %{
        "entity_reads" => %{"accounts" => accounts, "schema_version" => 1},
        "hook_execution" => hook_execution,
        "lifecycle_read" => plan.lifecycle_read,
        "period_read" => plan.period_read
      }

      {:ok,
       Map.put(
         dependencies,
         "dependency_digest",
         Digest.component("manual-journal-dependencies", dependencies)
       )}
    else
      false -> {:error, :manual_journal_dependency_changed}
      {:error, _reason} = error -> error
    end
  end

  @impl true
  def rejected_dependencies(plan, reason) do
    dependencies = %{
      "entity_reads" => %{"accounts" => plan.accounts, "schema_version" => 1},
      "hook_execution" => NativeDependencyEvidence.reject(plan.hook_plan, reason),
      "lifecycle_read" => plan.lifecycle_read,
      "period_read" => plan.period_read
    }

    Map.put(
      dependencies,
      "dependency_digest",
      Digest.component("manual-journal-dependencies", dependencies)
    )
  end

  @impl true
  def create_document(tenant, _canonical, payload, opts) do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    attrs =
      payload
      |> entry_attrs(tenant.id)
      |> Map.put(:lineage_kind, :manual_workflow)
      |> Map.put(:lineage_key, "#{payload["source_system"]}:#{payload["source_id"]}")

    ResourceWriter.create_adapter_document(
      JournalEntry,
      :create,
      attrs,
      ash_opts,
      &set_journal_write_context(&1, opts)
    )
  end

  @impl true
  def update_document(tenant, document, _canonical, payload, opts) do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    case lock_document(tenant.id, document.id) do
      %JournalEntry{lineage_kind: :manual_workflow} = locked ->
        attrs =
          payload
          |> entry_attrs(tenant.id)
          |> Map.drop([:posted_at, :reverses_entry_id, :status, :tenant_id])

        locked
        |> Changeset.for_update(:update_draft, attrs, ash_opts)
        |> set_journal_write_context(opts)
        |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true))

      _other ->
        {:error, :manual_journal_update_target_missing}
    end
  end

  @impl true
  def semantic_action(tenant, document, action, _canonical, payload, opts)
      when action in @semantic_actions do
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant.id, actor)

    case lock_document(tenant.id, document.id) do
      %JournalEntry{lineage_kind: :manual_workflow} = locked ->
        run_semantic_action(tenant, locked, action, payload, ash_opts, opts)

      _other ->
        {:error, :manual_journal_action_target_missing}
    end
  end

  def semantic_action(_tenant, _document, action, _canonical, _payload, _opts),
    do: {:error, {:manual_journal_semantic_action_not_supported, action}}

  @impl true
  def effective_payload(_input_payload, document) do
    document = get_document(document.tenant_id, document.id) || document
    loaded = Ash.load!(document, :lines, tenant: document.tenant_id, authorize?: false)

    %{
      "id" => loaded.id,
      "source_id" => loaded.source_id,
      "source_system" => loaded.source_system,
      "connection_id" => loaded.connection_id,
      "entry_number" => loaded.entry_number,
      "entry_date" => loaded.entry_date,
      "document_date" => loaded.document_date,
      "effective_date" => loaded.effective_date,
      "posting_period" => loaded.posting_period,
      "status" => loaded.status,
      "approval_status" => loaded.approval_status,
      "posted_at" => loaded.posted_at,
      "memo" => loaded.memo,
      "reverses_entry_id" => loaded.reverses_entry_id,
      "currency" => loaded.currency,
      "functional_currency" => loaded.functional_currency,
      "primary_transaction_currency" => loaded.primary_transaction_currency,
      "rate_date" => loaded.rate_date,
      "rate_provenance" => loaded.rate_provenance,
      "currency_schema_version" => loaded.currency_schema_version,
      "currency_conversion_status" => loaded.currency_conversion_status,
      "dimensions" => loaded.dimensions || %{},
      "metadata" => loaded.metadata || %{},
      "lines" => Enum.map(Enum.sort_by(loaded.lines, & &1.line_number), &line_payload/1)
    }
    |> ManualJournalCodec.normalize_payload()
  end

  @doc "Returns the exact canonical head and live document content bound by form recovery."
  @spec recovery_base(Ecto.UUID.t(), JournalEntry.t()) ::
          {:ok, map()}
          | {:error,
             :manual_journal_recovery_target_missing
             | :manual_journal_recovery_base_integrity_invalid}
  def recovery_base(tenant_id, %JournalEntry{id: document_id}) do
    Repo.with_tenant(tenant_id, fn ->
      case get_document(tenant_id, document_id) do
        %JournalEntry{} = current -> current_recovery_base(tenant_id, current)
        nil -> {:error, :manual_journal_recovery_target_missing}
      end
    end)
  end

  defp current_recovery_base(tenant_id, current) do
    document_content_hash =
      ManualJournalCodec.content_hash(%{
        document_type: @document_type,
        payload: effective_payload(%{}, current)
      })

    case latest_version(tenant_id, current.id) do
      nil ->
        {:ok,
         %{
           "document_content_hash" => document_content_hash,
           "version_content_hash" => document_content_hash,
           "version_id" => nil
         }}

      _version ->
        stored_recovery_base(tenant_id, current.id, document_content_hash)
    end
  end

  defp stored_recovery_base(tenant_id, document_id, document_content_hash) do
    case StoredIntegrity.current_head(tenant_id, document_id, [@document_type]) do
      {:ok, %{content_hash: content_hash, version: version}} ->
        {:ok,
         %{
           "document_content_hash" => document_content_hash,
           "version_content_hash" => content_hash,
           "version_id" => version.id
         }}

      {:error, _reason} ->
        {:error, :manual_journal_recovery_base_integrity_invalid}
    end
  end

  @doc "Creates a non-root baseline head for a pre-activation manual journal."
  def bootstrap_head(tenant, %JournalEntry{} = document, _opts \\ []) do
    Repo.document_version_xact_lock(tenant.id, document.id)

    case latest_version(tenant.id, document.id) do
      nil ->
        with %JournalEntry{lineage_kind: :manual_workflow} = locked <-
               lock_document(tenant.id, document.id),
             payload = effective_payload(%{}, locked),
             content_hash =
               ManualJournalCodec.content_hash(%{document_type: @document_type, payload: payload}),
             {:ok, version} <-
               Versioning.create_version(locked, @document_type, tenant.id,
                 transition_baseline?: true,
                 payload_map: payload,
                 canonical: canonical_metadata(payload),
                 canonical_content_hash: content_hash,
                 canonical_content_hash_version: ManualJournalCodec.content_hash_version()
               ),
             {:ok, _lines} <-
               persist_payload_lines(tenant.id, locked.id, version.id, payload, nil),
             {:ok, %{content_hash: ^content_hash, version: %{id: version_id}}}
             when version_id == version.id <-
               StoredIntegrity.current_head(tenant.id, locked.id, [@document_type]) do
          {:ok, %{document: locked, version: version, payload: payload}}
        else
          nil ->
            {:error, :manual_journal_bootstrap_target_missing}

          {:error, :stored_history_missing} ->
            {:error, :manual_journal_bootstrap_integrity_invalid}

          {:error, reason}
          when reason in [
                 :stored_history_integrity_invalid,
                 :stored_history_head_invalid,
                 :stored_mutation_graph_invalid,
                 :stored_history_coverage_invalid
               ] ->
            {:error, :manual_journal_bootstrap_integrity_invalid}

          {:error, _reason} = error ->
            error
        end

      _version ->
        case StoredIntegrity.current_head(tenant.id, document.id, [@document_type]) do
          {:ok, %{version: version}} ->
            {:ok, %{document: document, version: version, payload: version.payload}}

          {:error, _reason} ->
            {:error, :manual_journal_bootstrap_integrity_invalid}
        end
    end
  end

  @impl true
  def persist_version(%{
        tenant: tenant,
        document: document,
        parent: parent,
        payload: payload,
        content_hash: content_hash,
        content_hash_version: content_hash_version,
        mutation_id: mutation_id,
        version_id: version_id,
        semantic_action: semantic_action,
        opts: opts
      }) do
    version_opts = [
      payload_map: payload,
      canonical: canonical_metadata(payload),
      canonical_content_hash: content_hash,
      canonical_content_hash_version: content_hash_version,
      mutation_id: mutation_id,
      version_id: version_id,
      parent_version_id: parent && parent.id
    ]

    version_opts =
      if semantic_action == :delete_draft,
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
  def persist_lines(tenant, document, version, _canonical, opts) do
    payload = effective_payload(%{}, document)
    persist_payload_lines(tenant.id, document.id, version.id, payload, Keyword.get(opts, :actor))
  end

  @impl true
  def operation(%{"semantic_action" => "post"}, _base), do: :patch
  def operation(%{"semantic_action" => "update_memo"}, _base), do: :correct
  def operation(%{"semantic_action" => "delete_draft"}, _base), do: :tombstone
  def operation(%{"semantic_action" => "reverse"}, _base), do: :correct
  def operation(_command, nil), do: :create
  def operation(_command, _base), do: :replace

  @impl true
  def enqueue_policies(version, _tenant_id, _opts), do: {:ok, version}

  defp run_semantic_action(_tenant, document, :post, _payload, ash_opts, opts) do
    document
    |> Changeset.for_update(:manual_post, %{}, ash_opts)
    |> set_journal_write_context(opts)
    |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true))
  end

  defp run_semantic_action(_tenant, document, :update_memo, payload, ash_opts, _opts) do
    document
    |> Changeset.for_update(:manual_update_memo, %{memo: payload["memo"]}, ash_opts)
    |> Changeset.set_context(%{provenance_manual_journal_writer?: true})
    |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true))
  end

  defp run_semantic_action(_tenant, document, :delete_draft, _payload, ash_opts, opts) do
    tombstone = %{
      "accepted_at" => opts |> Keyword.fetch!(:accepted_at) |> DateTime.to_iso8601(),
      "command" => "delete_draft",
      "schema_version" => 1
    }

    metadata = Map.put(document.metadata || %{}, "manual_tombstone", tombstone)

    document
    |> Changeset.for_update(:delete_manual_draft, %{metadata: metadata}, ash_opts)
    |> Changeset.set_context(%{provenance_manual_journal_writer?: true})
    |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true))
  end

  defp run_semantic_action(tenant, document, :reverse, payload, ash_opts, opts) do
    with %{"manual_reversal" => reversal} <- payload["metadata"],
         true <- reversal["original_entry_id"] == document.id,
         {:ok, requested_date} <- Date.from_iso8601(reversal["requested_entry_date"]),
         {:ok, effective_date} <- Date.from_iso8601(reversal["effective_entry_date"]),
         true <-
           effective_date == PeriodLock.first_open_date(tenant.id, requested_date),
         attrs <-
           JournalEntryReversal.build_reversal_attrs(document, tenant.id,
             entry_date: effective_date
           ),
         attrs <- reversal_attrs(attrs, document, reversal, opts),
         {:ok, reversal_entry, reversal_notifications} <-
           ResourceWriter.create_adapter_document(
             JournalEntry,
             :create,
             attrs,
             ash_opts,
             &Changeset.set_context(&1, %{
               provenance_manual_journal_writer?: true,
               skip_hooks: true
             })
           ),
         true <- reversal_entry.id == reversal["reversal_entry_id"],
         metadata <- Map.put(document.metadata || %{}, "manual_reversal", reversal),
         {:ok, original, original_notifications} <-
           document
           |> Changeset.for_update(:mark_manual_reversed, %{metadata: metadata}, ash_opts)
           |> Changeset.set_context(%{provenance_manual_journal_writer?: true})
           |> Ash.update(Keyword.put(ash_opts, :return_notifications?, true)),
         {:ok, _dispatch_count} <- dispatch_reversal_posted(reversal_entry) do
      {:ok, original, reversal_notifications ++ original_notifications}
    else
      false -> {:error, :manual_journal_reversal_evidence_changed}
      :error -> {:error, :manual_journal_reversal_evidence_missing}
      {:error, _reason} = error -> error
      _other -> {:error, :manual_journal_reversal_evidence_invalid}
    end
  end

  defp reversal_attrs(attrs, document, reversal, opts) do
    actor_id = Backfill.Actor.user_id(Keyword.get(opts, :actor))

    lines =
      attrs.lines
      |> Enum.zip(document.lines)
      |> Enum.map(fn {line, original_line} ->
        source_ref = line.source_line_id || "journal-line:#{original_line.id}"
        Map.put(line, :source_line_id, "reverse:#{source_ref}")
      end)

    attrs
    |> Map.put(:id, reversal["reversal_entry_id"])
    |> Map.put(:source_id, reversal["reversal_source_id"])
    |> Map.put(:source_system, document.source_system)
    |> Map.put(:connection_id, document.connection_id)
    |> Map.put(:lineage_kind, :manual_workflow)
    |> Map.put(:lineage_key, "#{document.lineage_key}:manual-reversal")
    |> Map.put(:policy_id, nil)
    |> Map.put(:canonical_document_id, nil)
    |> Map.put(:canonical_document_version_id, nil)
    |> Map.put(:lines, lines)
    |> Map.put(:metadata, %{
      "manual_reverse_root" => %{
        "actor_id" => actor_id,
        "command_digest" => reversal["command_digest"],
        "original_entry_id" => document.id,
        "schema_version" => 1
      }
    })
  end

  defp dispatch_reversal_posted(reversal_entry) do
    payload = Events.journal_entry_payload(reversal_entry)

    Webhooks.dispatch_event(
      reversal_entry.tenant_id,
      "journal_entry.posted",
      payload,
      Events.idempotency_key("journal_entry.posted", reversal_entry)
    )
  end

  defp entry_attrs(payload, tenant_id) do
    %{
      tenant_id: tenant_id,
      source_id: payload["source_id"],
      source_system: payload["source_system"],
      connection_id: payload["connection_id"],
      entry_date: payload["effective_date"] || payload["entry_date"],
      entry_number: payload["entry_number"],
      document_date: payload["document_date"] || payload["entry_date"],
      effective_date: payload["effective_date"] || payload["entry_date"],
      posting_period: payload["posting_period"],
      status: atom(payload["status"] || "draft"),
      approval_status: atom(payload["approval_status"] || "draft"),
      posted_at: payload["posted_at"],
      memo: payload["memo"],
      reverses_entry_id: payload["reverses_entry_id"],
      currency: payload["currency"],
      functional_currency: payload["functional_currency"],
      primary_transaction_currency: payload["primary_transaction_currency"],
      rate_date: payload["rate_date"],
      rate_provenance: payload["rate_provenance"],
      currency_schema_version: payload["currency_schema_version"],
      currency_conversion_status: atom(payload["currency_conversion_status"]),
      dimensions: payload["dimensions"] || %{},
      metadata: payload["metadata"] || %{},
      lines: Enum.map(payload["lines"] || [], &line_attrs(&1, tenant_id))
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp line_attrs(line, tenant_id) do
    %{
      tenant_id: tenant_id,
      line_number: line["line_number"],
      source_line_id: line["line_ref"],
      account_id: line["account_id"],
      account_code: line["account_code"],
      debit_amount: line["debit_amount"],
      credit_amount: line["credit_amount"],
      transaction_currency: line["transaction_currency"],
      transaction_debit_amount: line["transaction_debit_amount"],
      transaction_credit_amount: line["transaction_credit_amount"],
      functional_currency: line["functional_currency"],
      functional_debit_amount: line["functional_debit_amount"],
      functional_credit_amount: line["functional_credit_amount"],
      exchange_rate: line["exchange_rate"],
      exchange_rate_date: line["exchange_rate_date"],
      exchange_rate_source: line["exchange_rate_source"],
      exchange_rate_metadata: line["exchange_rate_metadata"],
      valuation_basis: atom(line["valuation_basis"]),
      class_id: line["class_id"],
      location_id: line["location_id"],
      dimensions: line["dimensions"] || %{},
      metadata: line["metadata"] || %{},
      memo: line["description"]
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp line_payload(line) do
    %{
      "line_number" => line.line_number,
      "line_ref" => line.source_line_id || "journal-line:#{line.id}",
      "account_id" => line.account_id,
      "account_code" => line.account_code,
      "debit_amount" => line.debit_amount,
      "credit_amount" => line.credit_amount,
      "transaction_currency" => line.transaction_currency,
      "transaction_debit_amount" => line.transaction_debit_amount,
      "transaction_credit_amount" => line.transaction_credit_amount,
      "functional_currency" => line.functional_currency,
      "functional_debit_amount" => line.functional_debit_amount,
      "functional_credit_amount" => line.functional_credit_amount,
      "exchange_rate" => line.exchange_rate,
      "exchange_rate_date" => line.exchange_rate_date,
      "exchange_rate_source" => line.exchange_rate_source,
      "exchange_rate_metadata" => line.exchange_rate_metadata,
      "valuation_basis" => line.valuation_basis,
      "description" => line.memo,
      "class_id" => line.class_id,
      "location_id" => line.location_id,
      "dimensions" => line.dimensions || %{},
      "metadata" => line.metadata || %{}
    }
  end

  defp persist_payload_lines(tenant_id, document_id, version_id, payload, actor) do
    lines =
      Enum.map(payload["lines"] || [], fn line ->
        debit = decimal(line["debit_amount"]) || Decimal.new(0)
        credit = decimal(line["credit_amount"]) || Decimal.new(0)

        %{
          line_number: line["line_number"],
          line_ref: line["line_ref"],
          description: line["description"],
          amount: if(Decimal.positive?(debit), do: debit, else: Decimal.negate(credit)),
          dimensions:
            (line["dimensions"] || %{})
            |> Map.put("account_id", line["account_id"])
            |> Map.put("account_code", line["account_code"])
            |> Map.put("debit_amount", line["debit_amount"])
            |> Map.put("credit_amount", line["credit_amount"])
            |> Map.put("transaction_currency", line["transaction_currency"])
            |> Map.put("functional_currency", line["functional_currency"])
            |> Map.put("exchange_rate", line["exchange_rate"])
        }
      end)

    line_opts = if actor, do: [authorize?: false, actor: actor], else: [authorize?: false]
    LinesPersistence.persist_lines(tenant_id, document_id, version_id, lines, line_opts)
  end

  defp prepare_native_attestation(opts) do
    semantic_action = Keyword.get(opts, :semantic_action)

    action_type =
      if Keyword.get(opts, :provenance_document_exists?, false), do: :update, else: :create

    hook_opts =
      if semantic_action in @semantic_actions,
        do: [execution_surface: :not_hook_capable],
        else: []

    NativeDependencyEvidence.attest("JournalEntry", action_type, hook_opts)
  end

  defp account_reads(tenant_id, payload) do
    account_ids =
      payload
      |> Map.get("lines", [])
      |> Enum.map(& &1["account_id"])
      |> Enum.uniq()
      |> Enum.sort()

    if Enum.any?(account_ids, &(Ecto.UUID.cast(&1) == :error)) do
      {:error, :manual_journal_account_id_invalid}
    else
      accounts =
        Account
        |> where([account], account.tenant_id == ^tenant_id and account.id in ^account_ids)
        |> order_by([account], asc: account.id)
        |> lock("FOR SHARE")
        |> Repo.all()

      if Enum.map(accounts, &to_string(&1.id)) == account_ids do
        {:ok,
         Enum.map(accounts, fn account ->
           %{
             "active" => account.active,
             "id" => account.id,
             "schema_version" => 1,
             "type" => account.type
           }
         end)}
      else
        {:error, :manual_journal_account_dependency_invalid}
      end
    end
  end

  defp lifecycle_read(tenant_id, opts) do
    case Keyword.get(opts, :provenance_target_locator) do
      locator when is_map(locator) ->
        case locate_document(tenant_id, locator) do
          nil ->
            {:ok, %{"exists" => false, "schema_version" => 1}}

          document ->
            {:ok,
             %{
               "exists" => true,
               "id" => document.id,
               "lineage_kind" => Atom.to_string(document.lineage_kind),
               "reverses_entry_id" => document.reverses_entry_id,
               "status" => Atom.to_string(document.status),
               "schema_version" => 1
             }}
        end

      _other ->
        {:error, :manual_journal_target_locator_missing}
    end
  end

  defp period_read(tenant_id, payload, opts) do
    tenant =
      Tenant
      |> where([tenant], tenant.id == ^tenant_id)
      |> lock("FOR SHARE")
      |> Repo.one()

    date =
      case Keyword.get(opts, :semantic_action) do
        :reverse -> get_in(payload, ["metadata", "manual_reversal", "effective_entry_date"])
        _other -> payload["effective_date"] || payload["entry_date"]
      end

    if tenant do
      {:ok,
       %{
         "books_closed_through" => tenant.books_closed_through,
         "closing_date_enforcement" => tenant.closing_date_enforcement,
         "effective_entry_date" => date,
         "rate_date" => payload["rate_date"],
         "rate_provenance" => payload["rate_provenance"],
         "schema_version" => 1
       }}
    else
      {:error, :manual_journal_tenant_dependency_missing}
    end
  end

  defp canonical_metadata(payload) do
    total =
      payload
      |> Map.get("lines", [])
      |> Enum.reduce(Decimal.new(0), fn line, acc ->
        Decimal.add(acc, decimal(line["debit_amount"]) || Decimal.new(0))
      end)

    %{
      currency: payload["functional_currency"] || payload["currency"] || "USD",
      document_date: parse_date(payload["document_date"] || payload["entry_date"]),
      effective_date: parse_date(payload["effective_date"] || payload["entry_date"]),
      status: atom(payload["status"]),
      total_amount: total
    }
  end

  defp latest_version(tenant_id, document_id) do
    Backfill.Resources.CanonicalVersion
    |> where(
      [version],
      version.tenant_id == ^tenant_id and version.document_id == ^document_id and
        version.document_type == ^@document_type and version.latest == true
    )
    |> Repo.one()
  end

  defp lock_document(tenant_id, document_id) do
    JournalEntry
    |> where(
      [entry],
      entry.tenant_id == ^tenant_id and entry.id == ^document_id and
        entry.lineage_kind == :manual_workflow
    )
    |> lock("FOR UPDATE")
    |> Repo.one()
    |> case do
      nil -> nil
      document -> Ash.load!(document, :lines, tenant: tenant_id, authorize?: false)
    end
  end

  defp locator_connection(query, nil), do: where(query, [entry], is_nil(entry.connection_id))
  defp locator_connection(query, id), do: where(query, [entry], entry.connection_id == ^id)

  defp set_journal_write_context(changeset, opts) do
    override =
      case Keyword.get(opts, :context) do
        %{period_unlock: {:password, password}} = context when is_binary(password) ->
          Map.take(context, [:period_unlock, :period_unlock_reason, :period_unlock_context])

        _ ->
          %{}
      end

    Changeset.set_context(changeset, Map.put(override, :provenance_manual_journal_writer?, true))
  end

  defp ash_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp ash_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  defp atom(nil), do: nil
  defp atom(value) when is_atom(value), do: value
  defp atom(value) when is_binary(value), do: String.to_existing_atom(value)

  defp parse_date(%Date{} = date), do: date
  defp parse_date(value) when is_binary(value), do: Date.from_iso8601!(value)

  defp decimal(nil), do: nil
  defp decimal(%Decimal{} = value), do: value
  defp decimal(value) when is_binary(value), do: Decimal.new(value)
  defp decimal(value) when is_integer(value), do: Decimal.new(value)
  defp decimal(value) when is_float(value), do: Decimal.from_float(value)
end
