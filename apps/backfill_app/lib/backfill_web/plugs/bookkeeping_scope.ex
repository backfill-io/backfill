# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Plugs.BookkeepingScope do
  @moduledoc """
  Allows a restricted API key only on a specific command with an explicit
  field allowlist. Existing writers retain the full REST contract. Both
  checks run before the idempotency cache, including on replay.
  """
  import Plug.Conn
  import Ash.Query, only: [filter: 2]

  alias Backfill.BookkeepingAccess
  alias Backfill.Resources.Finance.{Account, Customer, Invoice}
  alias BackfillWeb.Plugs.RequireScope

  def init(operation), do: operation

  def call(conn, operation) do
    broad =
      if operation == :journal_create,
        do: ["ledger:write", "finance:write"],
        else: "finance:write"

    actor = conn.assigns[:actor]

    cond do
      RequireScope.allowed?(conn, broad) ->
        conn

      profile_allowed?(conn, operation) and BookkeepingAccess.granted?(actor, operation) and
          permitted?(operation, conn.params, actor) ->
        assign(conn, :actor, %{actor | bookkeeping_operation: operation})

      true ->
        RequireScope.call(conn, broad)
    end
  end

  defp profile_allowed?(conn, :invoice_approve), do: conn.assigns.api_client.profile == "operator"
  defp profile_allowed?(_, _), do: true

  defp permitted?(:invoice_create, %{"status" => "draft", "lines" => lines} = params, actor) do
    fields =
      ~w(status invoice_id document_number customer_id customer_name document_date issued_at due_at currency total_amount lines memo)

    keys = ~w(line_ref line_type description amount account_id quantity unit_amount)

    only?(params, fields) and is_binary(params["invoice_id"]) and params["invoice_id"] != "" and
      is_binary(params["document_number"] || params["invoice_id"]) and rows?(lines, keys) and
      customer?(actor, params["customer_id"]) and accounts?(actor, lines, "account_id", "revenue")
  end

  defp permitted?(:invoice_submit, params, _actor), do: only?(params, ["id"])

  defp permitted?(:invoice_approve, params, _actor), do: only?(params, ~w(id expected_revision))

  defp permitted?(:invoice_post, params, _actor), do: only?(params, ~w(id expected_updated_at))

  defp permitted?(
         :invoice_pdf,
         %{
           "record_type" => "invoice",
           "content_type" => "application/pdf",
           "base64_content" => "JVBERi0" <> _,
           "filename" => name
         } = params,
         _actor
       ) do
    is_binary(name) and String.ends_with?(String.downcase(name), ".pdf") and
      only?(params, ~w(record_type record_id filename content_type base64_content))
  end

  defp permitted?(
         :payment_create,
         %{"status" => "completed", "allocations" => allocations, "customer_id" => customer} =
           params,
         actor
       ) do
    fields =
      ~w(amount currency status customer_id occurred_at reference_number memo deposit_to_account_id allocations dimensions)

    only?(params, fields) and customer?(actor, customer) and
      rows?(allocations, ~w(invoice_id amount allocated_at)) and
      invoices?(actor, customer, allocations) and
      accounts?(actor, [params], "deposit_to_account_id", "asset")
  end

  defp permitted?(:journal_create, %{"lines" => lines} = params, actor) do
    only?(params, ~w(entry_date memo currency status lines)) and
      rows?(lines, ~w(account_id debit_amount credit_amount memo)) and
      accounts?(actor, lines, "account_id", nil)
  end

  defp permitted?(:bank_expenses, %{"transactions" => rows} = params, actor) do
    only?(params, ["transactions"]) and
      rows?(rows, ~w(id action transaction_type expense_account_id)) and
      Enum.all?(rows, &expense?/1) and accounts?(actor, rows, "expense_account_id", "expense")
  end

  defp permitted?(_, _, _), do: false

  defp expense?(%{"id" => id, "transaction_type" => "expense"} = row),
    do: is_binary(id) and Map.get(row, "action", "categorize") == "categorize"

  defp expense?(_), do: false

  defp rows?(rows, keys), do: is_list(rows) and rows != [] and Enum.all?(rows, &only?(&1, keys))

  defp only?(params, allowed), do: is_map(params) and map_size(Map.drop(params, allowed)) == 0

  defp customer?(actor, id) do
    uuid?(id) and
      match?({:ok, %Customer{}}, Ash.get(Customer, id, actor: actor, tenant: actor.tenant.id))
  end

  defp invoices?(actor, customer, rows) do
    ids = Enum.map(rows, & &1["invoice_id"])

    with true <- Enum.all?(ids, &uuid?/1),
         {:ok, invoices} <-
           Invoice
           |> filter(id in ^ids and customer_id == ^customer and approval_status == :approved)
           |> Ash.read(actor: actor, tenant: actor.tenant.id) do
      length(invoices) == length(ids)
    else
      _ -> false
    end
  end

  defp uuid?(id), do: is_binary(id) and Ecto.UUID.cast(id) == {:ok, id}

  # Validate the complete selection in one tenant-scoped query before any writes.
  # A payment received into receivables would debit and credit the same account.
  defp accounts?(actor, rows, field, type) do
    ids = rows |> Enum.map(&Map.get(&1, field)) |> Enum.uniq()

    with true <- Enum.all?(ids, &uuid?/1),
         {:ok, accounts} <-
           Account
           |> filter(id in ^ids and active == true)
           |> Ash.read(actor: actor, tenant: actor.tenant.id) do
      length(accounts) == length(ids) and
        (is_nil(type) or Enum.all?(accounts, &(&1.type == type and &1.slot != "ar")))
    else
      _ -> false
    end
  end
end
