# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.InvoiceImport do
  @moduledoc """
  Reviews an already issued, unpaid invoice. Only the approving member creates
  the canonical invoice. Delivery is never part of this command.
  """

  import Ecto.Query

  alias Backfill.{Actor, ApprovalSettings, FinancialProposals, Repo}
  alias Backfill.FinancialProposals.{InvoicePDF, Submitter}
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Money.Currency
  alias Backfill.Policies.Config
  alias Backfill.Resources.Finance.{Account, Customer, Invoice, Item}
  alias Backfill.Resources.Tenant

  @header ~w(customer_id document_number document_date due_date currency total_amount)
  @line ~w(description account_id amount)
  @pricing ~w(quantity unit_price)

  def prepare(actor, input) do
    with true <-
           Submitter.authorized?(actor) or FinancialProposals.can_write(actor, :operator) == :ok,
         tenant_id = actor.tenant.id,
         {:ok, payload, summary, _settings} <-
           Repo.with_tenant(tenant_id, fn -> review(tenant_id, input) end) do
      {:ok, payload, summary}
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  def commit(
        %{kind: :invoice_import, origin: origin, tenant_id: tenant_id, status: :draft} = proposal,
        %Actor{tenant: %{id: tenant_id}, user: %{id: _}} = actor
      )
      when origin in [:api, :operator] do
    with :ok <- FinancialProposals.can_write(actor, proposal.origin) do
      run = fn -> commit_locked(proposal, actor) end

      if Repo.in_transaction?(),
        do: Repo.with_tenant(tenant_id, run),
        else: FinancialProposals.transaction(actor, run)
    end
  end

  def commit(_, _), do: {:error, :forbidden}

  defp commit_locked(proposal, actor) do
    with {:ok, payload, summary, settings} <- review(proposal.tenant_id, proposal.payload),
         :ok <- InvoicePDF.check(proposal, :commit),
         true <- payload == proposal.payload,
         true <- FinancialProposals.digest(payload) == proposal.digest,
         true <-
           is_map(proposal.result) and Map.take(proposal.result, Map.keys(summary)) == summary,
         false <- source_taken?(proposal.tenant_id, proposal.id) do
      create_invoice(proposal, actor, settings)
    else
      {:error, :duplicate_invoice} = duplicate -> duplicate
      _ -> {:error, :stale_proposal}
    end
  end

  defp review(tenant_id, input) do
    with {:ok, payload} <- normalize(input),
         {:ok, settings} <- posting_settings(tenant_id, payload),
         {:ok, summary} <- references(tenant_id, payload),
         :ok <- available_number(tenant_id, payload["document_number"]) do
      {:ok, payload, summary, settings}
    end
  end

  defp normalize(%{"lines" => [_ | _] = lines} = input) when length(lines) <= 1000 do
    with true <- fields?(Map.delete(input, "lines"), @header),
         {:ok, customer_id} <- uuid(input["customer_id"]),
         number = String.trim(input["document_number"]),
         true <- String.length(number) <= 255 and not String.match?(number, ~r/[[:cntrl:]]/),
         true <- byte_size(input["currency"]) == 3,
         {:ok, currency} <- Currency.normalize_code(input["currency"]),
         true <- valid_dates?(input["document_date"], input["due_date"]),
         {:ok, normalized} <- invoice_lines(lines, currency, input["total_amount"]) do
      {:ok,
       %{
         input
         | "customer_id" => customer_id,
           "document_number" => number,
           "currency" => currency,
           "lines" => normalized
       }}
    else
      {:error, {:invalid_proposal, _}} = error -> error
      _ -> invalid("Check the invoice fields, customer ID, number, dates, and currency.")
    end
  end

  defp normalize(_), do: invalid("Provide between 1 and 1,000 invoice lines.")

  defp fields?(map, keys) do
    map_size(map) == length(keys) and
      Enum.all?(keys, fn key ->
        value = Map.get(map, key)

        is_binary(value) and String.valid?(value) and String.trim(value) != "" and
          not String.contains?(value, <<0>>)
      end)
  end

  defp uuid(<<_::binary-size(36)>> = value), do: Ecto.UUID.cast(value)
  defp uuid(_), do: :error

  defp valid_dates?(issued, due) when byte_size(issued) == 10 and byte_size(due) == 10 do
    with {:ok, %Date{year: year} = from} when year > 0 <- Date.from_iso8601(issued),
         {:ok, to} <- Date.from_iso8601(due) do
      Date.compare(from, to) != :gt
    else
      _ -> false
    end
  end

  defp valid_dates?(_, _), do: false

  defp invoice_lines(lines, currency, total) do
    with {:ok, digits} <- Currency.exponent(currency),
         {:ok, expected} <- amount(total, digits),
         {items, sum} <-
           Enum.reduce_while(lines, {[], Decimal.new(0)}, fn line, acc ->
             add_line(line, digits, acc)
           end),
         true <- Decimal.equal?(sum, expected) do
      {:ok, Enum.reverse(items)}
    else
      _ -> invalid("Use positive invoice lines with matching prices, quantities, and total.")
    end
  end

  defp add_line(line, digits, {items, sum}) do
    with true <- is_map(line),
         {item_id, fields} = Map.pop(line, "item_id"),
         true <- fields?(fields, @line) or fields?(fields, @line ++ @pricing),
         {:ok, item_ref} <- item_ref(line, item_id),
         true <- String.length(line["description"]) <= 2000,
         {:ok, account_id} <- uuid(line["account_id"]),
         {:ok, value} <- amount(line["amount"], digits),
         true <- matches_price?(line, value) do
      item =
        Map.merge(fields, %{
          "account_id" => account_id,
          "description" => String.trim(line["description"])
        })

      {:cont, {[Map.merge(item, item_ref) | items], Decimal.add(sum, value)}}
    else
      _ -> {:halt, :error}
    end
  end

  defp item_ref(line, _) when not is_map_key(line, "item_id"), do: {:ok, %{}}

  defp item_ref(_, id) do
    with {:ok, id} <- uuid(id), do: {:ok, %{"item_id" => id}}
  end

  defp matches_price?(%{"quantity" => quantity, "unit_price" => price}, amount) do
    with {:ok, units} <- positive(quantity),
         {:ok, rate} <- positive(price) do
      # Two 24-digit factors must compare exactly, even beyond Decimal's default precision.
      Decimal.Context.with(%{Decimal.Context.get() | precision: 48}, fn ->
        Decimal.equal?(Decimal.mult(units, rate), amount)
      end)
    else
      _ -> false
    end
  end

  defp matches_price?(_, _), do: true

  defp amount(value, digits) do
    with {:ok, decimal} <- positive(value),
         true <- Decimal.scale(Decimal.normalize(decimal)) <= digits do
      {:ok, decimal}
    else
      _ -> :error
    end
  end

  defp positive(value) do
    with true <- byte_size(value) <= 24 and String.match?(value, ~r/\A[0-9]+(?:\.[0-9]+)?\z/),
         decimal = Decimal.new(value),
         true <- Decimal.positive?(decimal) do
      {:ok, decimal}
    else
      _ -> :error
    end
  end

  # Proposal-only clients may submit IDs for validation. These locked reads
  # supply the human review and must never be returned in the API receipt.
  defp posting_settings(tenant_id, payload) do
    settings =
      Repo.one(
        from(t in Tenant,
          where: t.id == ^tenant_id,
          select:
            struct(t, [
              :id,
              :books_closed_through,
              :functional_currency,
              :posting_mode,
              :approval_settings
            ]),
          lock: "FOR SHARE"
        )
      )

    if not is_nil(settings) and settings.functional_currency == payload["currency"] and
         PeriodLock.status(settings, Date.from_iso8601!(payload["document_date"])) == :open do
      {:ok, settings}
    else
      invalid("Use the company's functional currency and an open accounting period.")
    end
  end

  defp references(tenant_id, payload) do
    customer =
      Repo.one(
        from(c in Customer,
          where: c.tenant_id == ^tenant_id and c.id == ^payload["customer_id"],
          select: map(c, [:id, :name, :currency, :updated_at]),
          lock: "FOR SHARE"
        )
      )

    with true <- not is_nil(customer) and customer.currency in [nil, payload["currency"]],
         {:ok, accounts, names} <- posting_accounts(tenant_id, payload["lines"]),
         {:ok, items} <- sold_items(tenant_id, payload["lines"], lock: true) do
      summary = %{
        "customer_name" => customer.name,
        "invoice_number" => payload["document_number"],
        "account_names" => names,
        "references_digest" => references_digest(customer, accounts, items)
      }

      # Drafts staged without items must keep matching their stored summary.
      if items == [],
        do: {:ok, summary},
        else: {:ok, Map.put(summary, "item_names", Map.new(items, &{&1.id, &1.name}))}
    else
      {:error, :invalid_item} ->
        invalid("Use active products or services that this company sells.")

      _ ->
        invalid("Check the customer, active revenue accounts, and invoice posting accounts.")
    end
  end

  @doc "Bind the reviewed names. Invoices without items keep their original digest."
  def references_digest(customer, accounts, []),
    do: FinancialProposals.digest({customer, accounts})

  def references_digest(customer, accounts, items),
    do: FinancialProposals.digest({customer, accounts, items})

  @doc "The active products and services on these lines, or an error if any is unavailable."
  def sold_items(tenant_id, lines, opts \\ []) do
    ids = for %{"item_id" => id} <- lines, uniq: true, do: id

    query =
      from(i in Item,
        where: i.tenant_id == ^tenant_id and i.id in ^ids and i.active and i.is_sold,
        order_by: i.id,
        select: map(i, [:id, :name])
      )

    query = if opts[:lock], do: from(i in query, lock: "FOR SHARE"), else: query
    items = if ids == [], do: [], else: Repo.all(query)
    if length(items) == length(ids), do: {:ok, items}, else: {:error, :invalid_item}
  end

  @doc "Invoice lines in the shape that the canonical invoice and its policy read."
  def document_lines(lines) do
    Enum.map(lines, fn line ->
      {item_id, line} = Map.pop(line, "item_id")
      line = Map.put(line, "line_type", "line_item")
      if item_id, do: Map.put(line, "product_id", item_id), else: line
    end)
  end

  defp posting_accounts(tenant_id, lines) do
    ids = lines |> Enum.map(& &1["account_id"]) |> Enum.uniq()
    slots = Config.required_slots_for_document_type("invoice")

    accounts =
      Repo.all(
        from(a in Account,
          where: a.tenant_id == ^tenant_id and a.active and (a.id in ^ids or a.slot in ^slots),
          order_by: a.id,
          select: map(a, [:id, :name, :type, :slot, :updated_at]),
          lock: "FOR SHARE"
        )
      )

    names = for a <- accounts, a.type == "revenue" and a.id in ids, into: %{}, do: {a.id, a.name}

    if map_size(names) == length(ids) and slots -- Enum.map(accounts, & &1.slot) == [],
      do: {:ok, accounts, names},
      else: :error
  end

  defp available_number(tenant_id, number) do
    :ok = Repo.advisory_xact_lock(tenant_id, "invoice-import:" <> String.downcase(number))

    duplicate =
      from(i in Invoice,
        where: i.tenant_id == ^tenant_id,
        where:
          fragment("lower(btrim(?)) = lower(?)", i.document_number, ^number) or
            fragment("lower(btrim(?->>'document_number')) = lower(?)", i.metadata, ^number)
      )

    if Repo.exists?(duplicate), do: {:error, :duplicate_invoice}, else: :ok
  end

  # The canonical workflow also supports upserts by source identity. This
  # command may only create, even if an existing invoice has since been renumbered.
  defp source_taken?(tenant_id, proposal_id) do
    Repo.exists?(
      from(i in Invoice,
        where: i.tenant_id == ^tenant_id and is_nil(i.connection_id),
        where: i.source_system == "ui" and i.source_id == ^source_id(proposal_id)
      )
    )
  end

  defp source_id(proposal_id), do: "invoice-import:#{proposal_id}"

  defp create_invoice(proposal, actor, settings) do
    input = proposal.payload
    pending? = ApprovalSettings.requires_approval?(settings, "invoice")

    lines =
      input["lines"]
      |> document_lines()
      |> Enum.with_index(1)
      |> Enum.map(fn {line, index} -> Map.put(line, "line_key", "#{proposal.id}:#{index}") end)

    payload =
      input
      |> Map.drop(["due_date"])
      |> Map.merge(%{
        "invoice_id" => source_id(proposal.id),
        "customer_name" => proposal.result["customer_name"],
        "metadata" => %{
          "document_number" => input["document_number"],
          "financial_proposal_id" => proposal.id
        },
        "status" => "open",
        "approval_status" => if(pending?, do: "pending_approval", else: "approved"),
        "payment_status" => "unpaid",
        "amount_paid" => "0",
        "balance_due" => input["total_amount"],
        "issued_at" => input["document_date"] <> "T00:00:00Z",
        "due_at" => input["due_date"] <> "T00:00:00Z",
        "lines" => lines
      })

    opts = FinancialProposals.workflow_opts(actor, :create, proposal.command_key, nil, __MODULE__)

    with {:ok, result} <- InvoiceWorkflow.process(actor.tenant, payload, opts) do
      {:ok,
       %{
         "document_id" => result.document_id,
         "document_version_id" => result.document_version_id,
         "mutation_id" => result.mutation_id,
         "state" => "imported",
         "posting" => if(pending?, do: "pending_approval", else: "processing")
       }}
    end
  end

  defp invalid(message), do: {:error, {:invalid_proposal, message}}
end
