# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Preview do
  @moduledoc """
  Read-only impact review for current, authorized financial proposal revisions.

  The caller supplies the reviewed proposals, after checking membership and task
  pairing. Each fingerprint covers the individual intent, evidence, policy snapshot
  and referenced financial state. Selection-dependent blockers are separate so that
  the same item can be checked again under the approval lock after its parent
  invoice is imported. Both the fingerprint and an empty blocker list are required.

  Only unblocked items contribute to projected totals. Lines for an invoice that
  still needs company approval describe the eventual impact if approved. Returned
  labels and identifiers belong to the human reviewer, never the submitter receipt.
  """

  alias Backfill.{Actor, FinancialProposals, Repo, Tenants}
  alias Backfill.FinancialProposals.{InvoicePDF, ReviewAccess}
  alias Backfill.FinancialProposals.Preview.{Ledger, References}
  alias Backfill.LedgerCI.SnapshotTransaction
  alias Backfill.LedgerCI.TransitionPlanner.ReadSet
  alias Backfill.Money.Currency

  @supported [:invoice_import, :payment, :journal_entry, :bank_deposit, :bank_category]

  def build(%Actor{tenant: %{id: tenant_id}, user: %{id: _}} = actor, proposals)
      when is_list(proposals) and length(proposals) in 1..100 do
    with :ok <- ReviewAccess.session(actor),
         true <- Enum.all?(proposals, &reviewable?(&1, tenant_id)),
         true <-
           Enum.all?(
             proposals,
             &(&1.kind not in @supported or ReviewAccess.allowed?(actor, &1.kind))
           ),
         selected = MapSet.new(proposals, & &1.id),
         true <- MapSet.size(selected) == length(proposals) do
      read_snapshot(tenant_id, fn -> forecast(actor, proposals, selected) end)
    else
      _ -> {:error, :invalid_selection}
    end
  end

  def build(_, _), do: {:error, :invalid_selection}

  defp forecast(actor, proposals, selected) do
    with {:ok, tenant} <- Tenants.get_tenant(actor.tenant.id) do
      ctx = %{
        actor: %{actor | tenant: tenant},
        accounts: References.accounts(tenant.id),
        selected: selected
      }

      items = Enum.map(proposals, &project(ctx, &1)) |> check_dependencies(proposals)

      totals =
        items
        |> Enum.filter(&(&1.blockers == []))
        |> Enum.flat_map(& &1.lines)
        |> Ledger.totals(tenant.functional_currency)

      fingerprint =
        ReadSet.fingerprint(%{
          items: Enum.map(items, &Map.take(&1, [:id, :fingerprint, :blockers]))
        })

      {:ok,
       %{
         fingerprint: fingerprint,
         ready?: Enum.all?(items, &(&1.blockers == [])),
         items: items,
         totals: [totals]
       }}
    end
  end

  defp read_snapshot(tenant_id, run) do
    if Repo.in_transaction?() do
      Repo.with_tenant(tenant_id, run)
    else
      SnapshotTransaction.run(tenant_id, run) |> Repo.unwrap_transaction()
    end
  end

  defp reviewable?(
         %{
           tenant_id: id,
           status: :draft,
           id: key,
           digest: digest,
           payload: payload,
           result: result
         },
         id
       )
       when is_binary(key) and is_map(payload) and is_map(result) do
    digest == FinancialProposals.digest(payload)
  end

  defp reviewable?(_, _), do: false

  defp project(ctx, p) do
    base = %{
      id: p.id,
      kind: p.kind,
      digest: p.digest,
      currency: ctx.actor.tenant.functional_currency
    }

    try do
      project(ctx, p, base)
    rescue
      _ in [
        ArgumentError,
        KeyError,
        FunctionClauseError,
        Decimal.Error,
        Ecto.Query.CastError,
        BadMapError
      ] ->
        blocked(base, :invalid_proposal)
    end
  end

  defp project(ctx, p, base) do
    tenant = ctx.actor.tenant
    currency = base.currency

    with true <- p.kind in @supported,
         :ok <- valid_currency(p, currency),
         {:ok, date} <- effective_date(p),
         {:ok, references, blockers} <- References.check(ctx, p, date),
         {:ok, impact} <- Ledger.project(tenant, ctx.accounts, p, date) do
      # A selected invoice acquires its ID during import. Check the resolved
      # ID for duplicate claims without changing the reviewed intent.
      {claims, refs} = claims(p, date, references)

      fingerprint =
        ReadSet.fingerprint(%{
          schema_version: 1,
          tenant_id: tenant.id,
          company:
            Map.take(tenant, [
              :functional_currency,
              :books_closed_through,
              :posting_mode,
              :approval_settings,
              :closing_date_enforcement
            ]),
          item: base,
          evidence: Map.get(p, :evidence),
          references: refs,
          projection: impact
        })

      totals = Ledger.totals(impact.lines, currency)

      base
      |> Map.merge(impact)
      |> Map.merge(%{
        claims: claims,
        fingerprint: fingerprint,
        blockers: blockers ++ impact.blockers,
        debits: totals.debits,
        credits: totals.credits
      })
    else
      {:error, code} when is_atom(code) -> blocked(base, code)
      _ -> blocked(base, :unsupported_proposal)
    end
  end

  defp blocked(base, code) do
    Map.merge(base, %{
      fingerprint: ReadSet.fingerprint(base),
      claims: [],
      blockers: [code],
      warnings: [],
      checks: %{},
      lines: [],
      debits: "0",
      credits: "0",
      read_set_fingerprint: nil,
      semantic_hash: nil
    })
  end

  defp effective_date(%{kind: :invoice_import, payload: input}),
    do: Date.from_iso8601(input["document_date"])

  defp effective_date(%{kind: :payment, payload: input}),
    do: Date.from_iso8601(input["payment_date"])

  defp effective_date(%{kind: :journal_entry, payload: input}),
    do: Date.from_iso8601(input["entry_date"])

  defp effective_date(%{payload: input}) do
    with {:ok, posted, _} <- DateTime.from_iso8601(input["posted_at"]),
         do: {:ok, DateTime.to_date(posted)}
  end

  defp valid_currency(p, currency) do
    with true <- p.payload["currency"] == currency,
         true <-
           p.kind not in [:bank_deposit, :bank_category, :journal_entry] or currency == "USD",
         {:ok, digits} <- Currency.exponent(currency) do
      if valid_amounts?(p, digits), do: :ok, else: {:error, :invalid_amount}
    else
      _ -> {:error, :unsupported_currency}
    end
  end

  defp valid_amounts?(%{kind: :journal_entry}, _), do: true

  defp valid_amounts?(%{kind: :invoice_import, payload: input}, digits) do
    lines = input["lines"]

    is_list(lines) and length(lines) in 1..1000 and
      Enum.all?([input["total_amount"] | Enum.map(lines, & &1["amount"])], &money?(&1, digits))
  end

  defp valid_amounts?(%{kind: :bank_category, payload: %{"amount" => "-" <> value}}, digits),
    do: money?(value, digits)

  defp valid_amounts?(%{payload: input}, digits), do: money?(input["amount"], digits)

  defp money?(value, digits) do
    is_binary(value) and byte_size(value) <= 24 and Regex.match?(~r/\A\d+(?:\.\d+)?\z/, value) and
      Decimal.positive?(Decimal.new(value)) and
      Decimal.scale(Decimal.normalize(Decimal.new(value))) <= digits
  end

  # Each receipt was reviewed against one balance. A second allocation must
  # observe a new revision, even when both amounts would fit the old balance.
  defp check_dependencies(items, proposals) do
    counts = Enum.frequencies(Enum.flat_map(items, & &1.claims))

    checked =
      Enum.map(items, fn summary ->
        {claims, item} = Map.pop!(summary, :claims)

        if Enum.any?(claims, &(counts[&1] > 1)),
          do: block(item, :conflicting_selection),
          else: item
      end)

    by_id = Map.new(checked, &{&1.id, &1})

    Enum.zip_with(checked, proposals, fn item, proposal ->
      case by_id[proposal.payload["invoice_proposal_id"]] do
        %{blockers: [_ | _]} -> block(item, :invoice_blocked)
        _ -> item
      end
    end)
  end

  defp block(item, code), do: %{item | blockers: [code | item.blockers]}

  defp claims(%{payload: input}, date, %{invoice: invoice} = refs) do
    {target, invoice} =
      Map.pop(invoice, :resolved_id, input["invoice_id"] || input["invoice_proposal_id"])

    amount = Decimal.normalize(Decimal.new(input["amount"]))
    account = input["deposit_account_id"] || input["deposit_to_account_id"]
    event = {:payment, invoice.customer_id, account, date, invoice.currency, amount}
    claims = [{:invoice, target}, event]
    bank = if input["bank_transaction_id"], do: [{:bank, input["bank_transaction_id"]}], else: []
    {bank ++ claims, %{refs | invoice: invoice}}
  end

  defp claims(%{kind: :bank_category, payload: input}, _, refs),
    do: {[{:bank, input["bank_transaction_id"]}], refs}

  defp claims(%{kind: :invoice_import, payload: input} = proposal, _, refs) do
    number = {:number, String.downcase(input["document_number"])}

    case InvoicePDF.hash(proposal) do
      nil -> {[number], refs}
      hash -> {[number, {:invoice_pdf, hash}], refs}
    end
  end

  defp claims(_, _, refs), do: {[], refs}
end
