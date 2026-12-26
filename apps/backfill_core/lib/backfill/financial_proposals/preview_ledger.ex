# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Preview.Ledger do
  @moduledoc """
  Projects the incremental impact of new proposals in the functional currency.

  Invoice and receipt forecasts run the installed policies twice over one resolved
  LedgerCI manifest. The proposal ID is the logical identity of the future document.
  A receipt only forecasts its payment entry. The separately reviewed allocation
  changes the invoice balance, without recognizing revenue a second time.
  These checks cover the projected delta, never certify the whole ledger, and do
  not persist a version, manifest, policy run or journal.
  """

  alias Backfill.ApprovalSettings
  alias Backfill.FinancialProposals.InvoiceImport
  alias Backfill.Ledger.{PeriodLock, PostingPeriod}
  alias Backfill.LedgerCI.{CanonicalJSON, ExecutionManifests, Invariants, SemanticHash}
  alias Backfill.LedgerCI.TransitionPlanner.ReadSet
  alias Backfill.Money.Currency
  alias Backfill.Policies.{Config, Execution, InvoicePack, PaymentPack, Registry}

  def project(tenant, accounts, proposal, date) do
    with {:ok, version, bundles, forecast, warnings} <- prepare(tenant, proposal, date),
         {:ok, lines} <- forecast.(),
         {:ok, replay} <- forecast.(),
         {:ok, rows} <- rows(lines, accounts) do
      {entries, runs, coverage} = lineage(version, bundles, lines)
      semantic_hash = hash(version, bundles, lines)

      checks =
        Invariants.evaluate(%{
          entries: entries,
          policy_runs: runs,
          accounting_equation_control_points: [equation(rows, version.currency)],
          expected_policy_coverage: coverage,
          candidate_policy_coverage: runs,
          closed_period_effects:
            if(PeriodLock.status(tenant, date) == :open, do: [], else: [date]),
          base_quarantine: [],
          candidate_quarantine: [],
          first_semantic_hash: semantic_hash,
          second_semantic_hash: hash(version, bundles, replay)
        })

      failures = for %{blocking: true, status: :failed, name: name} <- checks, do: name
      reads = ReadSet.build([version], bundles, [], entries)

      {:ok,
       %{
         lines: rows,
         semantic_hash: semantic_hash,
         read_set_fingerprint: ReadSet.fingerprint(reads),
         checks: Map.new(checks, &{&1.name, &1.status}),
         blockers: failures,
         warnings: warnings
       }}
    end
  end

  @doc "Check the invoice policy before importing an invoice that may have linked receipts."
  def check_invoice(tenant, %{kind: :invoice_import, payload: input} = proposal) do
    check_policy(tenant, proposal, input["document_date"], :invalid_invoice_policy)
  end

  @doc "Check the payment policy for an Inbox receipt without requiring a Workspace selection."
  def check_payment(tenant, %{kind: :payment, payload: input} = proposal) do
    check_policy(tenant, proposal, input["payment_date"], :invalid_payment)
  end

  defp check_policy(tenant, proposal, date_text, fallback) do
    with {:ok, date} <- Date.from_iso8601(date_text),
         {:ok, _, _, forecast, _} <- prepare(tenant, proposal, date),
         {:ok, _lines} <- forecast.() do
      :ok
    else
      {:error, :invalid_dimensions} = error -> error
      _ -> {:error, fallback}
    end
  end

  defp prepare(tenant, proposal, date) do
    version = %{
      id: proposal.id,
      document_id: proposal.id,
      tenant_id: tenant.id,
      payload_hash: proposal.digest,
      currency: tenant.functional_currency,
      effective_date: date,
      document_date: date
    }

    case proposal.kind do
      :bank_category ->
        {:ok, version, [], fn -> {:ok, []} end, [:category_only]}

      :journal_entry ->
        {:ok, version, [], fn -> journal(proposal.payload["lines"], version.currency) end, []}

      :invoice_import ->
        lines = InvoiceImport.document_lines(proposal.payload["lines"])
        payload = Map.put(proposal.payload, "lines", lines)
        policy(tenant, version, "invoice", InvoicePack, payload, payload["total_amount"])

      kind when kind in [:payment, :bank_deposit] ->
        input = proposal.payload
        target = input["invoice_id"] || input["invoice_proposal_id"]

        payload = %{
          "deposit_to_account_id" =>
            input["deposit_to_account_id"] || input["deposit_account_id"],
          "invoice_id" => target,
          "allocations" => [%{"invoice_id" => target, "amount" => input["amount"]}],
          "amount" => input["amount"],
          "status" => "completed"
        }

        version = %{version | currency: input["currency"] || version.currency}
        policy(tenant, version, "payment", PaymentPack, payload, input["amount"])
    end
  end

  defp policy(tenant, base, type, module, payload, amount) do
    version =
      Map.merge(base, %{
        document_type: "finance." <> type,
        payload: payload,
        total_amount: Decimal.new(amount)
      })

    doc = Map.take(version, [:document_type, :tenant_id, :id])
    policies = Registry.list_applicable_to_document(doc) |> Registry.resolve_conflicts(doc)

    case policies do
      [%{module: ^module} = policy] ->
        mode = Config.get_posting_mode(policy, tenant, type)
        resolved = ExecutionManifests.resolve(version, policy, tenant, mode)

        bundle = %{
          manifest: resolved.components,
          policy_meta: policy,
          execution_config: resolved.execution_config
        }

        forecast = fn -> run_policy(module, version, tenant, mode, resolved.execution_config) end
        {:ok, version, [bundle], forecast, approval_warnings(tenant, type, mode)}

      _ ->
        {:error, :unsupported_policy}
    end
  end

  defp run_policy(module, version, tenant, mode, config) do
    # Draft generation only warns about missing dimensions. A reviewer cannot
    # repair immutable policy lines, so enforce the posting rules before settlement.
    with {:ok, %{lines: [_ | _] = lines}} <- Execution.run(module, version, tenant, mode, config),
         :ok <- check_dimensions(mode, lines, version.document_type, config) do
      {:ok, lines}
    else
      {:error, %{type: :dimension_validation}} -> {:error, :invalid_dimensions}
      _ -> {:error, :policy_execution_failed}
    end
  end

  defp check_dimensions(:auto_post, _, _, _), do: :ok

  defp check_dimensions(:require_approval, lines, type, config),
    do: Execution.validate_draft_dimensions(lines, type, config)

  # A payment settles the invoice immediately. Its journal is a separate
  # decision governed by the resolved policy, including any policy override.
  defp approval_warnings(tenant, type, mode) do
    cond do
      type == "invoice" and ApprovalSettings.requires_approval?(tenant, type) ->
        [:invoice_approval_required]

      mode == :require_approval ->
        [:journal_approval_required]

      true ->
        []
    end
  end

  defp journal(lines, currency) when is_list(lines) and length(lines) in 2..1000 do
    {:ok, digits} = Currency.exponent(currency)

    Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, acc} ->
      with {:ok, debit} <- amount(line["debit_amount"], digits),
           {:ok, credit} <- amount(line["credit_amount"], digits),
           true <- Decimal.positive?(debit) != Decimal.positive?(credit) do
        valued = %{
          account_id: line["account_id"],
          debit_amount: debit,
          credit_amount: credit,
          functional_debit_amount: debit,
          functional_credit_amount: credit,
          transaction_debit_amount: debit,
          transaction_credit_amount: credit
        }

        {:cont, {:ok, [valued | acc]}}
      else
        _ -> {:halt, {:error, :invalid_journal}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      error -> error
    end
  end

  defp journal(_, _), do: {:error, :invalid_journal}

  defp amount(nil, _), do: {:ok, Decimal.new(0)}

  defp amount(value, digits) do
    with true <-
           is_binary(value) and byte_size(value) <= 24 and
             Regex.match?(~r/\A\d+(?:\.\d+)?\z/, value),
         decimal = Decimal.new(value),
         true <- Decimal.scale(Decimal.normalize(decimal)) <= digits do
      {:ok, decimal}
    else
      _ -> :error
    end
  end

  defp rows(lines, accounts) do
    rows =
      for line <- lines,
          account = accounts[line.account_id],
          account.type in ~w(asset liability equity revenue expense) do
        %{
          account_id: account.id,
          account_name: account.name,
          account_type: account.type,
          debit: text(line.functional_debit_amount || 0),
          credit: text(line.functional_credit_amount || 0)
        }
      end

    if length(lines) == length(rows), do: {:ok, rows}, else: {:error, :invalid_account}
  end

  defp lineage(_, [], []), do: {[], [], []}

  defp lineage(version, bundles, lines) do
    base = %{
      id: version.id,
      tenant_id: version.tenant_id,
      status: :posted,
      functional_currency: version.currency,
      primary_transaction_currency: version.currency,
      lines: lines,
      lineage_key: "proposal:" <> version.id
    }

    case bundles do
      [] ->
        {[Map.put(base, :lineage_kind, :manual_workflow)], [], []}

      [bundle] ->
        coverage = %{
          tenant_id: version.tenant_id,
          canonical_document_id: version.document_id,
          canonical_document_version_id: version.id,
          policy_id: bundle.policy_meta.id
        }

        run =
          Map.merge(coverage, %{id: version.id, status: :completed, journal_entry_id: version.id})

        entry =
          Map.merge(
            coverage,
            Map.merge(base, %{lineage_kind: :policy_run, policy_run_id: run.id})
          )

        {[entry], [run], [coverage]}
    end
  end

  defp hash(version, [], lines), do: CanonicalJSON.sha256(%{version: version, lines: lines})

  defp hash(version, [bundle], lines) do
    SemanticHash.hash([
      %{
        lineage: %{
          document_id: version.document_id,
          document_version_id: version.id,
          policy_id: bundle.policy_meta.id
        },
        effective_date: version.effective_date,
        posting_period: PostingPeriod.for_date(version.effective_date),
        functional_currency: version.currency,
        primary_transaction_currency: version.currency,
        lines: lines
      }
    ])
  end

  # Revenue and expense deltas flow through earnings into equity.
  defp equation(rows, currency) do
    totals = totals(rows, currency)
    Map.put(totals, :name, "proposal_delta")
  end

  def totals(rows, currency) do
    zero = Decimal.new(0)

    start = %{
      assets: zero,
      liabilities: zero,
      equity: zero,
      net_income: zero,
      debits: zero,
      credits: zero
    }

    totals =
      Enum.reduce(rows, start, fn row, sums ->
        delta = Decimal.sub(row.debit, row.credit)

        sums = %{
          sums
          | debits: Decimal.add(sums.debits, row.debit),
            credits: Decimal.add(sums.credits, row.credit)
        }

        case row.account_type do
          "asset" ->
            %{sums | assets: Decimal.add(sums.assets, delta)}

          "liability" ->
            %{sums | liabilities: Decimal.sub(sums.liabilities, delta)}

          "equity" ->
            %{sums | equity: Decimal.sub(sums.equity, delta)}

          _ ->
            %{
              sums
              | equity: Decimal.sub(sums.equity, delta),
                net_income: Decimal.sub(sums.net_income, delta)
            }
        end
      end)

    Map.new(totals, fn {key, value} -> {key, text(value)} end) |> Map.put(:currency, currency)
  end

  defp text(value), do: value |> Decimal.new() |> Decimal.to_string(:normal)
end
