# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.PolicyJournalApproval.Review do
  @moduledoc false

  import Ecto.Query
  alias Backfill.{ApprovalSettings, Repo}
  alias Backfill.Ledger.JournalEntryReversal
  alias Backfill.Money.Currency
  alias Backfill.Policies.{Execution, ExecutionInputs, PaymentLifecycle}
  alias Backfill.Resources.{CanonicalVersion, ExecutionManifest, PolicyRun}
  alias Backfill.Resources.Finance.{Account, JournalEntry, JournalEntryLine}

  @invalid {:error, :invalid_draft}
  @stale {:error, :stale_review}

  # Called under the same document locks on both review and approval. The
  # server keeps the digest, never a client-supplied list of journal IDs.
  def load(actor, document_id, id) do
    tenant_id = actor.tenant.id

    with {:ok, entries} <- lock_entries(tenant_id, document_id, id),
         {:ok, accounts} <- accounts(tenant_id, entries),
         {:ok, review} <- assemble(entries),
         {:ok, version} <- source(review.entry),
         {:ok, run} <- policy_run(review.entry, :completed),
         :ok <- matching_policy(review.original_run, run),
         :ok <- validate_policy(run, version, review.entry),
         :ok <- validate_lines(review, actor.tenant.functional_currency) do
      data =
        {actor.tenant_user.id, version.id, version.payload_hash, run.manifest_hash,
         Enum.map(entries, &snapshot/1), accounts}

      digest =
        :crypto.hash(:sha256, :erlang.term_to_binary(data, [:deterministic]))
        |> Base.encode16(case: :lower)

      {:ok, Map.merge(review, %{digest: digest, accounts: accounts})}
    end
  end

  defp lock_entries(tenant_id, document_id, id) do
    entry =
      Repo.one(
        from(j in JournalEntry,
          where:
            j.id == ^id and j.tenant_id == ^tenant_id and j.canonical_document_id == ^document_id,
          lock: "FOR UPDATE"
        )
      )

    case entry do
      %{status: :draft, lineage_kind: :policy_run} ->
        entries = approval_set(entry)
        ids = Enum.map(entries, & &1.id)

        lines =
          Repo.all(
            from(l in JournalEntryLine,
              where: l.tenant_id == ^tenant_id and l.journal_entry_id in ^ids,
              order_by: [l.journal_entry_id, l.line_number, l.id],
              lock: "FOR UPDATE"
            )
          )
          |> Enum.group_by(& &1.journal_entry_id)

        {:ok, Enum.map(entries, &%{&1 | lines: Map.get(lines, &1.id, [])})}

      _ ->
        @stale
    end
  end

  defp approval_set(%{approval_set_id: nil} = entry), do: [entry]

  defp approval_set(entry) do
    Repo.all(
      from(j in JournalEntry,
        where: j.tenant_id == ^entry.tenant_id and j.approval_set_id == ^entry.approval_set_id,
        order_by: j.id,
        lock: "FOR UPDATE"
      )
    )
  end

  defp accounts(tenant_id, entries) do
    ids = for j <- entries, l <- j.lines, uniq: true, do: l.account_id

    accounts =
      Repo.all(
        from(a in Account,
          where: a.tenant_id == ^tenant_id and a.id in ^ids and a.active,
          select: map(a, [:id, :name, :code, :type, :slot]),
          order_by: a.id,
          lock: "FOR SHARE"
        )
      )

    if length(ids) == length(accounts), do: {:ok, accounts}, else: @invalid
  end

  defp assemble([%{approval_set_id: nil, reverses_entry_id: nil} = entry]) do
    {:ok, %{entry: entry, reversal: nil, original: nil, original_run: nil}}
  end

  defp assemble([_, _, _] = entries) do
    with {[original], drafts} <- Enum.split_with(entries, &(&1.status == :pending_reversal)),
         {[entry], [reversal]} <- Enum.split_with(drafts, &is_nil(&1.reverses_entry_id)),
         true <- same_correction?(original, reversal, entry),
         {:ok, run} <- policy_run(original, :pending_reversal) do
      {:ok, %{entry: entry, original: original, reversal: reversal, original_run: run}}
    else
      _ -> @invalid
    end
  end

  defp assemble(_), do: @invalid

  # A detached replacement is not a standalone draft. The original would
  # remain in the ledger if the replacement could post without its reversal.
  defp matching_policy(nil, run) do
    pending =
      from(j in JournalEntry,
        join: r in PolicyRun,
        on: r.id == j.policy_id and r.tenant_id == j.tenant_id,
        where:
          j.tenant_id == ^run.tenant_id and j.canonical_document_id == ^run.canonical_document_id,
        where: r.policy_id == ^run.policy_id and j.status == :pending_reversal
      )

    if Repo.exists?(pending), do: @invalid, else: :ok
  end

  defp matching_policy(%{policy_id: id}, %{policy_id: id}), do: :ok
  defp matching_policy(_, _), do: @invalid

  defp same_correction?(original, reversal, entry) do
    key = "policy_run:#{original.policy_id}:reversal:#{entry.canonical_document_version_id}"

    is_nil(original.reverses_entry_id) and reversal.reverses_entry_id == original.id and
      reversal.policy_id == original.policy_id and reversal.lineage_key == key and
      reversal.canonical_document_version_id == entry.canonical_document_version_id and
      Enum.all?([original, reversal, entry], fn j ->
        j.lineage_kind == :policy_run and j.canonical_document_id == entry.canonical_document_id
      end)
  end

  defp policy_run(entry, status) do
    query =
      from(r in PolicyRun,
        where:
          r.tenant_id == ^entry.tenant_id and r.id == ^entry.policy_id and r.status == ^status,
        where:
          r.journal_entry_id == ^entry.id and
            r.canonical_document_id == ^entry.canonical_document_id,
        where: r.canonical_document_version_id == ^entry.canonical_document_version_id,
        lock: "FOR UPDATE"
      )

    with true <- entry.lineage_key == "policy_run:#{entry.policy_id}",
         %PolicyRun{} = run <- Repo.one(query) do
      {:ok, run}
    else
      _ -> @invalid
    end
  end

  defp source(entry) do
    version =
      Repo.one(
        from(v in CanonicalVersion,
          where:
            v.tenant_id == ^entry.tenant_id and v.document_id == ^entry.canonical_document_id and
              v.id == ^entry.canonical_document_version_id and v.latest,
          lock: "FOR SHARE"
        )
      )

    validate_source(version)
  end

  defp validate_source(nil), do: @stale
  defp validate_source(%{version_type: :tombstone}), do: @stale
  defp validate_source(%{document_status: status}) when status in [:voided, :archived], do: @stale

  # FX runs own a separate approval record and reversal schedule.
  defp validate_source(%{document_type: "fx_revaluation"}), do: {:error, :unsupported_workflow}

  defp validate_source(version) do
    if PaymentLifecycle.payment?(version) and not PaymentLifecycle.completed?(version),
      do: @stale,
      else: {:ok, version}
  end

  defp validate_policy(%{posting_mode: :require_approval} = run, version, entry) do
    manifest =
      Repo.one(
        from(m in ExecutionManifest,
          where: m.tenant_id == ^run.tenant_id and m.composite_hash == ^run.manifest_hash
        )
      )

    with %ExecutionManifest{} <- manifest,
         {:ok, bundle} <- ExecutionInputs.from_manifest(manifest, version),
         true <- bundle.policy_meta.id == run.policy_id,
         config = bundle.execution_config,
         required =
           ApprovalSettings.requires_approval?(config.tenant_settings, version.document_type),
         false <-
           ApprovalSettings.unapproved_document?(version.document_type, version.payload, required),
         :ok <- Execution.validate_draft_dimensions(entry.lines, version.document_type, config) do
      :ok
    else
      {:error, %{type: :dimension_validation}} -> {:error, :invalid_dimensions}
      _ -> @invalid
    end
  end

  defp validate_policy(_, _, _), do: @invalid

  defp validate_lines(review, currency) do
    drafts = Enum.reject([review.entry, review.reversal], &is_nil/1)

    if Enum.all?(drafts, &valid_draft?(&1, currency)) and offsets_original?(review),
      do: :ok,
      else: @invalid
  end

  defp valid_draft?(entry, currency) do
    entry.status == :draft and entry.approval_status in [:draft, :pending_approval] and
      is_nil(entry.posted_at) and is_nil(entry.superseded_at) and
      entry.functional_currency == currency and length(entry.lines) >= 2 and
      Enum.all?(entry.lines, &valid_line?(&1, currency)) and
      balanced?(entry.lines, :functional_debit_amount, :functional_credit_amount) and
      transaction_balance_valid?(entry.lines)
  end

  defp valid_line?(line, currency) do
    line.functional_currency == currency and
      Currency.normalize_code(line.transaction_currency) == {:ok, line.transaction_currency} and
      valid_amounts?(line)
  end

  # The legacy amount is in transaction currency. Its side must agree with
  # both amounts shown to the reviewer, even when native totals cannot be added.
  defp valid_amounts?(
         %{credit_amount: nil, transaction_credit_amount: nil, functional_credit_amount: nil} =
           line
       ) do
    valid_side?(line.debit_amount, line.transaction_debit_amount, line.functional_debit_amount)
  end

  defp valid_amounts?(
         %{debit_amount: nil, transaction_debit_amount: nil, functional_debit_amount: nil} = line
       ) do
    valid_side?(line.credit_amount, line.transaction_credit_amount, line.functional_credit_amount)
  end

  defp valid_amounts?(_), do: false

  defp valid_side?(%Decimal{} = amount, %Decimal{} = transaction, %Decimal{} = functional) do
    Decimal.positive?(amount) and Decimal.equal?(amount, transaction) and
      Decimal.positive?(functional)
  end

  defp valid_side?(_, _, _), do: false

  # A settlement can exchange two currencies or include a gain, loss or
  # rounding line in the company's currency. Only like units can be summed.
  defp transaction_balance_valid?([first | _] = lines) do
    Enum.any?(lines, &(&1.transaction_currency != first.transaction_currency)) or
      balanced?(lines, :debit_amount, :credit_amount)
  end

  defp balanced?(lines, debit, credit) do
    zero = Decimal.new(0)

    lines
    |> Enum.reduce(zero, fn line, net ->
      Decimal.add(
        net,
        Decimal.sub(Map.fetch!(line, debit) || zero, Map.fetch!(line, credit) || zero)
      )
    end)
    |> Decimal.equal?(zero)
  end

  defp offsets_original?(%{original: nil}), do: true

  defp offsets_original?(%{original: original, reversal: reversal}) do
    length(original.lines) == length(reversal.lines) and
      Enum.zip(original.lines, reversal.lines)
      |> Enum.all?(fn {line, offset} ->
        line.account_id == offset.account_id and line.line_number == offset.line_number and
          (line.dimensions || %{}) == (offset.dimensions || %{}) and
          line.transaction_currency == offset.transaction_currency and
          line.functional_currency == offset.functional_currency and
          Enum.all?(JournalEntryReversal.reversed_amounts(line), fn {key, value} ->
            Map.fetch!(offset, key) == value
          end)
      end)
  end

  defp snapshot(entry) do
    {Map.take(entry, JournalEntry.__schema__(:fields)),
     Enum.map(entry.lines, &Map.take(&1, JournalEntryLine.__schema__(:fields)))}
  end
end
