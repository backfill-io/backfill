# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Search do
  @moduledoc "Search and recent records for the authenticated command palette."
  import Ecto.Query

  alias Backfill.Documents.RecordDisplay
  alias Backfill.Domains.Import
  alias Backfill.Permissions
  alias Backfill.Policies.AccountingPolicy
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, Customer, Invoice, Vendor}
  alias Backfill.Resources.Inbox.Task, as: InboxTask
  alias Backfill.Resources.QuarantineRecord

  @max_results 8
  @document_types [
    %{
      table: "finance_invoices",
      label: "Invoice",
      fields: ~w(source_id document_number),
      details: ~w(document_date total_amount currency)
    },
    %{
      table: "finance_credit_memos",
      label: "Credit Memo",
      fields: ~w(source_id document_number),
      details: ~w(document_date issued_at total_amount currency)
    },
    %{
      table: "finance_sales_receipts",
      label: "Sales Receipt",
      fields: ~w(source_id document_number receipt_number),
      details:
        ~w(customer_name description receipt_date document_date total_amount amount currency)
    },
    %{
      table: "finance_vendor_bills",
      label: "Bill",
      fields: ~w(source_id document_number),
      details: ~w(bill_date document_date total_amount currency)
    },
    %{
      table: "finance_bill_payments",
      label: "Bill Payment",
      fields: ~w(source_id payment_number),
      details: ~w(payment_date amount currency)
    },
    %{
      table: "finance_payments",
      label: "Payment",
      fields: ~w(source_id reference_number),
      details: ~w(occurred_at amount currency)
    },
    %{
      table: "finance_expenses",
      label: "Expense",
      fields: ~w(source_id expense_number description),
      details: ~w(vendor_name expense_date document_date amount currency)
    },
    %{
      table: "finance_deposits",
      label: "Deposit",
      fields: ~w(source_id document_number memo),
      details: ~w(deposit_date total_amount currency)
    },
    %{
      table: "finance_payouts",
      label: "Payout",
      fields: ~w(source_id description),
      details: ~w(arrival_date amount currency)
    },
    %{
      table: "finance_transfers",
      label: "Transfer",
      fields: ~w(source_id description),
      details: ~w(amount currency)
    },
    %{
      table: "finance_items",
      label: "Item",
      fields: ~w(name sku source_id description),
      details: []
    }
  ]

  # Keep matching independent of which identifier is shown. Only project the
  # label inputs for the limited hits, preserving decimal precision across JSON.
  # Parameters: $1 = tenant_id, $2 = ilike pattern, $3 = per-type limit
  @document_search_sql @document_types
                       |> Enum.map_join(" UNION ALL ", fn type ->
                         matches =
                           Enum.map_join(type.fields, " OR ", fn
                             "reference_number" -> "(metadata->>'reference_number') ILIKE $2"
                             field -> "#{field} ILIKE $2"
                           end)

                         columns =
                           Enum.map_join(type.fields ++ type.details, ", ", fn
                             "reference_number" ->
                               "metadata->'reference_number' AS reference_number"

                             amount when amount in ["amount", "total_amount"] ->
                               "#{amount}::text AS #{amount}"

                             field ->
                               field
                           end)

                         """
                         SELECT '#{type.label}' AS doc_type, to_jsonb(hit)
                         FROM (
                           SELECT id, #{columns}
                           FROM #{type.table}
                           WHERE tenant_id = $1::uuid AND (#{matches} OR id::text ILIKE $2)
                           ORDER BY inserted_at DESC LIMIT $3
                         ) AS hit
                         """
                       end)

  # Single UNION ALL for customer + vendor search
  @entity_search_sql """
  (SELECT id::text, 'Customer' AS entity_type, name AS display_label, email AS description
   FROM finance_customers
   WHERE tenant_id = $1::uuid AND (name ILIKE $2 OR email ILIKE $2 OR source_id ILIKE $2)
   ORDER BY name LIMIT $3)
  UNION ALL
  (SELECT id::text, 'Vendor' AS entity_type, name AS display_label, email AS description
   FROM finance_vendors
   WHERE tenant_id = $1::uuid AND (name ILIKE $2 OR email ILIKE $2 OR source_id ILIKE $2)
   ORDER BY name LIMIT $3)
  """

  def search(tenant_id, actor, query) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")

    if String.match?(query, ~r/[^\\%_\s]/u) do
      Repo.with_tenant(tenant_id, fn -> search_records(tenant_id, actor, query) end)
    else
      %{documents: [], entities: [], accounts: [], uploads: [], quarantine: [], policies: []}
    end
  end

  defp search_records(tenant_id, actor, query) do
    literal = String.replace(query, ["\\", "%", "_"], &("\\" <> &1))
    pattern = "%#{literal}%"
    params = [Ecto.UUID.dump!(tenant_id), pattern, @max_results]
    long_query? = String.length(query) >= 2

    %{
      documents: if(long_query?, do: documents(params), else: []),
      entities: if(long_query?, do: Repo.query!(@entity_search_sql, params).rows, else: []),
      accounts: if(long_query?, do: accounts(tenant_id, pattern), else: []),
      uploads:
        if(long_query?,
          do:
            Import.search_uploads!(query,
              tenant: tenant_id,
              actor: actor,
              query: [sort: [inserted_at: :desc], limit: @max_results]
            ),
          else: []
        ),
      quarantine: quarantine(tenant_id, pattern),
      policies: policies(tenant_id, pattern)
    }
  end

  defp documents(params) do
    for [type, record] <- Repo.query!(@document_search_sql, params).rows do
      [record["id"], type, RecordDisplay.label(record)]
    end
  end

  def recent(tenant_id, actor, tab) when tab in [:customers, :invoices] do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")

    Repo.with_tenant(tenant_id, fn ->
      case tab do
        :customers -> %{customers: customers(tenant_id), vendors: vendors(tenant_id)}
        :invoices -> %{invoices: invoices(tenant_id)}
      end
    end)
  end

  defp quarantine(tenant_id, pattern) do
    # A source can have multiple tasks. Keep one result per record, preferring an open task.
    task =
      from(t in InboxTask,
        where: t.tenant_id == parent_as(:record).tenant_id,
        where: t.source_type == "quarantine_record" and t.source_id == parent_as(:record).id,
        order_by: [desc: t.status in [:open, :in_progress], desc: t.inserted_at, desc: t.id],
        limit: 1,
        select: %{id: t.id}
      )

    from(q in QuarantineRecord, as: :record)
    |> join(:left_lateral, [], t in subquery(task), on: true)
    |> where([q], q.tenant_id == ^tenant_id)
    |> where([q], q.status in [:open, :investigating])
    |> where(
      [q],
      ilike(q.workflow, ^pattern) or
        ilike(q.reason, ^pattern) or
        ilike(fragment("?::text", q.id), ^pattern)
    )
    |> order_by([q], desc: q.inserted_at)
    |> limit(@max_results)
    |> select([q, t], %{
      id: q.id,
      task_id: t.id,
      workflow: q.workflow,
      reason: q.reason,
      status: q.status
    })
    |> Repo.all()
  end

  defp policies(tenant_id, pattern) do
    AccountingPolicy
    |> where([p], p.tenant_id == ^tenant_id or (is_nil(p.tenant_id) and p.is_template))
    |> where([p], ilike(p.name, ^pattern) or ilike(p.description, ^pattern))
    |> order_by([p], desc: p.inserted_at)
    |> limit(@max_results)
    |> select([p], %{id: p.id, name: p.name, description: p.description, tenant_id: p.tenant_id})
    |> Repo.all()
  end

  defp accounts(tenant_id, pattern) do
    Account
    |> where([a], a.tenant_id == ^tenant_id and a.active == true)
    |> where(
      [a],
      ilike(a.name, ^pattern) or
        ilike(a.code, ^pattern)
    )
    |> order_by([a], a.code)
    |> limit(@max_results)
    |> select([a], %{id: a.id, name: a.name, code: a.code, type: a.type})
    |> Repo.all()
  end

  defp customers(tenant_id) do
    Customer
    |> where([c], c.tenant_id == ^tenant_id)
    |> order_by([c], desc: c.updated_at)
    |> limit(@max_results)
    |> select([c], %{id: c.id, name: c.name, email: c.email})
    |> Repo.all()
  end

  defp vendors(tenant_id) do
    Vendor
    |> where([v], v.tenant_id == ^tenant_id)
    |> order_by([v], desc: v.updated_at)
    |> limit(@max_results)
    |> select([v], %{id: v.id, name: v.name, email: v.email})
    |> Repo.all()
  end

  defp invoices(tenant_id) do
    Invoice
    |> where([d], d.tenant_id == ^tenant_id)
    |> order_by([d], desc: d.updated_at)
    |> limit(@max_results)
    |> select(
      [d],
      map(d, [:id, :source_id, :document_number, :document_date, :total_amount, :currency])
    )
    |> Repo.all()
  end
end
