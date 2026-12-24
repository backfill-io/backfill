# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.InvoiceDepositsController do
  @moduledoc """
  Applies a reviewed pending deposit to exactly one fully outstanding invoice.
  The bank mutation owns the payment, allocation, and bank link together.
  """
  use BackfillWeb, :controller

  import Ash.Query, only: [filter: 2]
  import Ecto.Query, only: [from: 2]

  alias Backfill.BookkeepingAccess
  alias Backfill.FinancialProposals.Payment
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Matching.InvoiceMatcher
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, BankAccount, BankTransaction, Invoice}
  alias Backfill.Resources.Tenant
  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.ResponseHelpers
  alias BackfillWeb.Plugs.RequireScope
  alias BackfillWeb.SettlementErrors

  plug(BackfillWeb.Plugs.RequireScope, scope: "finance:read")
  plug(BackfillWeb.Plugs.RequireScope, scope: "banking:read")
  plug(:require_payment_scope)
  plug(:bind_body)
  plug(BackfillWeb.Plugs.Idempotency)

  action_fallback(BackfillWeb.Api.FallbackController)

  @ids ~w(invoice_id customer_id bank_account_id deposit_to_account_id)
  @fields @ids ++ ~w(amount currency posted_at expected_invoice_updated_at)

  defp require_payment_scope(conn, _opts) do
    if BookkeepingAccess.granted?(conn.assigns.actor, :invoice_deposit) or
         RequireScope.allowed?(conn, "finance:write") do
      conn
    else
      required = Enum.join(BookkeepingAccess.required_scopes(:invoice_deposit), ", ")

      conn
      |> put_status(:forbidden)
      |> json(
        ResponseHelpers.with_request_id(conn, %{
          status: "error",
          code: "forbidden",
          message: "To apply a deposit, grant #{required}."
        })
      )
      |> halt()
    end
  end

  # The API parser normally supplies raw_body. Also bind decoded JSON when the
  # request entered through an adapter that already consumed the request body.
  defp bind_body(conn, _opts) do
    if conn.assigns[:raw_body] in [nil, ""] and is_map(conn.body_params) and
         not is_struct(conn.body_params) and
         Enum.all?(conn.body_params, fn {_key, value} -> is_binary(value) end) do
      assign(conn, :raw_body, Jason.encode!(conn.body_params))
    else
      conn
    end
  end

  def apply_payment(conn, %{"id" => id}) do
    tenant = conn.assigns.current_tenant
    body = conn.body_params

    with {:ok, opts} <- command(conn),
         {:ok, amount} <- validate(id, body),
         {:ok, result} <- apply_deposit(tenant, id, body, amount, opts) do
      json(conn, %{
        object: "bank_invoice_payment",
        id: result.document_id,
        data: %{
          invoice_id: body["invoice_id"],
          bank_transaction_id: id,
          amount: body["amount"],
          currency: "USD"
        }
      })
    end
  end

  defp command(conn) do
    request_id = List.first(get_resp_header(conn, "x-request-id"))
    headers = get_req_header(conn, "idempotency-key")

    with [_] <- headers,
         {:ok, key} <- H.command_idempotency_key(request_id, headers) do
      {:ok,
       [
         actor: conn.assigns.actor,
         surface: :api,
         executor_id: "BackfillWeb.Api.InvoiceDepositsController",
         correlation_id: request_id,
         idempotency_scope: "bank-transaction:api:apply-payment",
         idempotency_key: key
       ]}
    else
      _ -> {:error, {:invalid_idempotency_key, "A single Idempotency-Key is required"}}
    end
  end

  defp validate(id, body) do
    with true <- is_map(body) and map_size(body) == length(@fields),
         true <- Enum.all?(@fields, &is_binary(body[&1])),
         true <- uuid?(id) and Enum.all?(@ids, &uuid?(body[&1])),
         "USD" <- body["currency"],
         true <- Regex.match?(~r/\A(?:0|[1-9][0-9]{0,11})(?:\.[0-9]{1,2})?\z/, body["amount"]),
         amount = Decimal.new(body["amount"]),
         true <- Decimal.positive?(amount) do
      {:ok, amount}
    else
      _ ->
        {:error,
         {:invalid_payload,
          %{deposit: "Expected exact reviewed IDs, dates and positive USD amount"}}}
    end
  end

  defp uuid?(id), do: Ecto.UUID.cast(id) == {:ok, id}

  # Lock the reviewed records until the mutation commits. A second request
  # must observe the updated payment state, even if it uses a different key.
  defp apply_deposit(tenant, id, body, amount, opts) do
    actor = Keyword.fetch!(opts, :actor)
    read = [actor: actor, tenant: tenant.id]

    Repo.with_tenant(tenant.id, fn ->
      with {:ok, txn} <- locked(BankTransaction, id, read),
           :ok <- check_deposit(txn, body, amount),
           :ok <- check_period(tenant.id, txn),
           {:ok, bank} <- locked(BankAccount, txn.bank_account_id, read),
           {:ok, gl} <- locked(Account, body["deposit_to_account_id"], read),
           :ok <- check_bank(bank, gl),
           {:ok, invoice} <- locked(Invoice, body["invoice_id"], read),
           :ok <- check_invoice(invoice, txn, body, amount),
           receipt =
             Map.put(body, "payment_date", Date.to_iso8601(DateTime.to_date(txn.posted_at))),
           :ok <- Payment.check_duplicate(actor, invoice.customer_id, receipt, :bank_application) do
        actor = BookkeepingAccess.bind_invoice_deposit(actor, txn, invoice)

        opts =
          Keyword.merge(opts, actor: actor, categorization: %{customer_id: invoice.customer_id})

        # A company's first native payment may be this one.
        ConnectionDefaults.ensure_api_connection_id!(tenant)
        # Propagate the mutation's reason before a nested rollback turns it
        # into a generic :rollback at the outer transaction boundary.
        case InvoiceMatcher.link_to_invoice(txn, tenant, %{invoice.id => amount}, opts) do
          {:ok, _} = applied -> applied
          {:error, reason} -> Repo.rollback(reason)
        end
      end
    end)
    |> case do
      {:ok, result} ->
        {:ok, result}

      {:error, {:not_found, _} = reason} ->
        {:error, reason}

      {:error, {:conflict, _} = reason} ->
        {:error, reason}

      {:error, %PeriodLock.PeriodClosedError{} = reason} ->
        {:error, reason}

      {:error, :duplicate_payment} ->
        conflict("This payment was already recorded. Review the existing receipt.")

      {:error, reason} ->
        case SettlementErrors.fetch(reason) do
          {:ok, {:conflict, _} = error} ->
            {:error, error}

          {:ok, {:invalid_payload, %{dimensions: _}}} ->
            conflict("Record this receipt manually with the required payment dimensions.")

          _ ->
            conflict("Could not apply the reviewed deposit. Refresh both records.")
        end
    end
  end

  defp locked(resource, id, opts) do
    resource
    |> filter(id == ^id)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(opts)
    |> case do
      {:ok, nil} -> {:error, {:not_found, "Reviewed record not found"}}
      result -> result
    end
  end

  defp check_deposit(txn, body, amount) do
    unassigned =
      ~w(expense_account_id expense_account_code revenue_account_id revenue_account_code
                    transfer_account_id transfer_account_code transfer_pair_id vendor_id category
                    canonical_document_version_id reconciled_at excluded_reason)a

    if txn.status == :pending and txn.transaction_type in [nil, "other", "deposit"] and
         Enum.all?(unassigned, &is_nil(Map.fetch!(txn, &1))) and
         txn.customer_id in [nil, body["customer_id"]] and txn.currency == "USD" and
         txn.bank_account_id == body["bank_account_id"] and Decimal.equal?(txn.amount, amount) and
         H.format_datetime(txn.posted_at) == body["posted_at"] do
      :ok
    else
      conflict("The deposit changed or is no longer pending and uncategorized")
    end
  end

  # Ledger posting runs after this commits. Hold the company settings so its
  # books cannot close between the check and the settled invoice.
  defp check_period(tenant_id, txn) do
    Repo.one!(from(t in Tenant, where: t.id == ^tenant_id, select: t.id, lock: "FOR SHARE"))
    PeriodLock.require_open(tenant_id, DateTime.to_date(txn.posted_at))
  end

  defp check_bank(bank, gl) do
    if bank.status == :active and bank.currency == "USD" and bank.gl_account_id == gl.id and
         gl.type == "asset" and gl.slot != "ar" and gl.active do
      :ok
    else
      conflict("Select the active USD bank account and its linked asset account")
    end
  end

  defp check_invoice(invoice, txn, body, amount) do
    if invoice.approval_status == :approved and
         invoice.currency == "USD" and invoice.customer_id == body["customer_id"] and
         H.format_datetime(invoice.updated_at) == body["expected_invoice_updated_at"] and
         is_struct(invoice.document_date, Date) and
         Date.compare(DateTime.to_date(txn.posted_at), invoice.document_date) != :lt and
         fully_outstanding?(invoice, amount) do
      :ok
    else
      conflict("Expected an unchanged, approved, unpaid invoice matching the full USD deposit")
    end
  end

  defp fully_outstanding?(invoice, amount) do
    paid = invoice.amount_paid || Decimal.new(0)
    due = invoice.balance_due || Decimal.sub(invoice.total_amount, paid)

    invoice.payment_status == :unpaid and Decimal.equal?(invoice.total_amount, amount) and
      Decimal.equal?(paid, 0) and Decimal.equal?(due, amount)
  end

  defp conflict(message), do: {:error, {:conflict, message}}
end
