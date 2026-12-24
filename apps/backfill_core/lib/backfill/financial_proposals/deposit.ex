# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Deposit do
  @moduledoc """
  Validates a screenshot-backed receipt against an existing invoice or the
  submitting client's proposed invoice. A link never approves its target.
  """
  import Ecto.Query

  alias Backfill.Domains.Finance
  alias Backfill.FinancialProposals
  alias Backfill.FinancialProposals.{Payment, Submitter}
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Money.Currency
  alias Backfill.Policies.Config
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, Proposal}

  @fields ~w(amount currency payment_date deposit_account_id)
  @targets ~w(invoice_id invoice_proposal_id)

  def prepare(actor, input) do
    with true <-
           Submitter.authorized?(actor) or FinancialProposals.can_write(actor, :operator) == :ok,
         {:ok, payload} <- validate(actor, input),
         {:ok, account} <- account(actor, payload),
         {:ok, payload, summary} <- target(actor, payload) do
      {:ok, payload, Map.merge(summary, account)}
    else
      {:error, :duplicate_payment} = duplicate -> duplicate
      _ -> {:error, :invalid_payment}
    end
  end

  def commit(proposal, actor) do
    with {:ok, payload} <- validate(actor, proposal.payload),
         {:ok, account} <- account(actor, payload),
         true <- proposal.result["account_digest"] == account["account_digest"],
         {:ok, resolved} <- resolve(proposal, actor) do
      Payment.commit(resolved, actor)
    else
      {:error, :invoice_not_ready} = pending -> pending
      _ -> {:error, :stale_proposal}
    end
  end

  defp validate(actor, input) when is_map(input) do
    with [key] <- Map.keys(Map.take(input, @targets)),
         true <- Map.drop(input, [key, "reference" | @fields]) == %{},
         true <- Enum.all?(@fields, &is_binary(input[&1])),
         true <- valid_reference?(Map.get(input, "reference", "-")),
         {:ok, target_id} <- uuid(input[key]),
         {:ok, account_id} <- uuid(input["deposit_account_id"]),
         true <- byte_size(input["payment_date"]) == 10,
         {:ok, %Date{year: year} = date} when year > 0 <- Date.from_iso8601(input["payment_date"]),
         :open <- PeriodLock.status(actor.tenant, date),
         true <- input["currency"] == actor.tenant.functional_currency,
         {:ok, digits} <- Currency.exponent(input["currency"]),
         true <- valid_amount?(input["amount"], digits) do
      {:ok, %{input | key => target_id, "deposit_account_id" => account_id}}
    else
      _ -> {:error, :invalid_payment}
    end
  end

  defp validate(_, _), do: {:error, :invalid_payment}

  defp uuid(<<_::binary-size(36)>> = id), do: Ecto.UUID.cast(id)
  defp uuid(_), do: :error

  defp valid_reference?(ref) do
    is_binary(ref) and String.trim(ref) != "" and String.length(ref) <= 255 and
      not String.match?(ref, ~r/[[:cntrl:]]/)
  end

  defp valid_amount?(value, digits) do
    byte_size(value) <= 24 and String.match?(value, ~r/\A[0-9]+(?:\.[0-9]+)?\z/) and
      Decimal.positive?(Decimal.new(value)) and
      Decimal.scale(Decimal.normalize(Decimal.new(value))) <= digits
  end

  defp account(actor, input) do
    slots = Config.required_slots_for_document_type("payment")
    id = input["deposit_account_id"]

    accounts =
      Repo.all(
        from(a in Account,
          where: a.tenant_id == ^actor.tenant.id and a.active,
          where: a.id == ^id or a.slot in ^slots,
          select: map(a, [:id, :name, :slot, :type, :updated_at]),
          order_by: a.id,
          lock: "FOR SHARE"
        )
      )

    with [] <- slots -- Enum.map(accounts, & &1.slot),
         %{type: "asset", slot: slot} = account when slot != "ar" <-
           Enum.find(accounts, &(&1.id == id)) do
      {:ok,
       %{
         "deposit_account_name" => account.name,
         "account_digest" => FinancialProposals.digest(accounts)
       }}
    else
      _ -> {:error, :invalid_payment}
    end
  end

  defp target(actor, %{"invoice_id" => _} = input), do: Payment.prepare(actor, input)

  defp target(actor, %{"invoice_proposal_id" => id} = input) do
    case parent(actor.tenant.id, actor.api_client_id, id) do
      %Proposal{status: :draft} = proposal ->
        preview_link(actor, input, proposal)

      %Proposal{status: :complete} = proposal ->
        Payment.prepare(actor, link(input, proposal.result["document_id"]))

      _ ->
        {:error, :invalid_payment}
    end
  end

  defp preview_link(actor, input, proposal) do
    invoice = proposal.payload
    amount = Decimal.new(input["amount"])

    with true <- invoice["currency"] == input["currency"],
         {:ok, issued} <- Date.from_iso8601(invoice["document_date"]),
         {:ok, received} <- Date.from_iso8601(input["payment_date"]),
         true <- Payment.valid_date?(received, issued),
         true <- Decimal.compare(amount, Decimal.new(invoice["total_amount"])) != :gt,
         :ok <- Payment.check_duplicate(actor, invoice["customer_id"], input) do
      {:ok, input,
       %{
         "customer_name" => proposal.result["customer_name"],
         "invoice_number" => invoice["document_number"],
         "customer_id" => invoice["customer_id"],
         "balance_due" => invoice["total_amount"],
         "parent_digest" => proposal.digest
       }}
    end
  end

  # A human may review imports from any submitter within this company.
  # A submitting key can reference only its own invoices.
  def parent(tenant_id, client_id, id) do
    query =
      from(p in Proposal,
        where: p.tenant_id == ^tenant_id and p.id == ^id and p.kind == :invoice_import,
        where: p.origin in [:api, :operator]
      )

    if client_id do
      Repo.one(from(p in query, where: p.api_client_id == ^client_id))
    else
      Repo.one(query)
    end
  end

  defp link(input, id),
    do: input |> Map.delete("invoice_proposal_id") |> Map.put("invoice_id", id)

  # The invoice payload binds the customer ID. Its displayed name is stored
  # separately, so it must match the receipt at preview and execution too.
  def linked?(receipt, parent) do
    receipt.result["parent_digest"] == parent.digest and
      receipt.result["customer_name"] == parent.result["customer_name"]
  end

  defp resolve(%{payload: %{"invoice_id" => _}} = proposal, _actor), do: {:ok, proposal}

  defp resolve(proposal, actor) do
    parent =
      parent(actor.tenant.id, proposal.api_client_id, proposal.payload["invoice_proposal_id"])

    with %Proposal{status: :complete} <- parent,
         true <- linked?(proposal, parent),
         true <- parent.digest == FinancialProposals.digest(parent.payload),
         input = link(proposal.payload, parent.result["document_id"]),
         {:ok, invoice} <-
           Finance.get_canonical_invoice(
             input["invoice_id"],
             FinancialProposals.opts(actor) ++ [load: [:customer], query: [lock: :for_update]]
           ),
         :approved <- invoice.approval_status,
         true <- unchanged?(invoice, parent, proposal) do
      result =
        Map.put(
          proposal.result,
          "invoice_digest",
          FinancialProposals.digest(Payment.invoice_summary(invoice))
        )

      {:ok, %{proposal | payload: input, result: result}}
    else
      false -> {:error, :stale_proposal}
      _ -> {:error, :invoice_not_ready}
    end
  end

  defp unchanged?(invoice, parent, proposal) do
    total = Decimal.new(parent.payload["total_amount"])

    invoice.customer_id == parent.payload["customer_id"] and
      match?(%{name: _}, invoice.customer) and
      invoice.customer.name == proposal.result["customer_name"] and
      invoice.currency == parent.payload["currency"] and
      invoice.document_number == parent.payload["document_number"] and
      invoice.document_date == Date.from_iso8601!(parent.payload["document_date"]) and
      Decimal.equal?(invoice.total_amount, total) and
      Decimal.equal?(Payment.invoice_balance(invoice), total)
  end
end
