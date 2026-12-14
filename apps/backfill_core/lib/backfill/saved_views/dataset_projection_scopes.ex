# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetProjectionScopes do
  @moduledoc false

  alias Backfill.Contracts.Surface.AccountProjectionData
  alias Backfill.Contracts.Surface.CustomerProjectionData
  alias Backfill.Contracts.Surface.ItemProjectionData
  alias Backfill.Contracts.Surface.PurchaseOrderProjectionData
  alias Backfill.Contracts.Surface.QuoteProjectionData
  alias Backfill.Contracts.Surface.SalesOrderProjectionData
  alias Backfill.Contracts.Surface.VendorCreditProjectionData
  alias Backfill.Contracts.Surface.VendorProjectionData
  alias Backfill.Resources.Finance.Account
  alias Backfill.Resources.Finance.Customer
  alias Backfill.Resources.Finance.Item
  alias Backfill.Resources.Finance.PurchaseOrder
  alias Backfill.Resources.Finance.Quote
  alias Backfill.Resources.Finance.SalesOrder
  alias Backfill.Resources.Finance.Vendor
  alias Backfill.Resources.Finance.VendorCredit

  import Ecto.Query

  def query(scope, tenant_id, filters, filter_fun) do
    %{query: query, row_mapper: row_mapper} = scope_definition(scope, tenant_id)
    {filter_fun.(query, filters), fn rows -> Enum.map(rows, row_mapper) end}
  end

  defp scope_definition(:quotes, tenant_id) do
    attributes = QuoteProjectionData.list_attributes()

    %{
      query:
        from(q in Quote,
          where: q.tenant_id == ^tenant_id,
          order_by: [desc: q.issued_at, desc: q.inserted_at],
          select: map(q, ^attributes)
        ),
      row_mapper: &QuoteProjectionData.list_row/1
    }
  end

  defp scope_definition(:purchase_orders, tenant_id) do
    attributes = PurchaseOrderProjectionData.list_attributes()

    %{
      query:
        from(po in PurchaseOrder,
          where: po.tenant_id == ^tenant_id,
          order_by: [desc: po.issued_at, desc: po.inserted_at],
          select: map(po, ^attributes)
        ),
      row_mapper: &PurchaseOrderProjectionData.list_row/1
    }
  end

  defp scope_definition(:vendor_credits, tenant_id) do
    attributes = VendorCreditProjectionData.list_attributes()

    %{
      query:
        from(vc in VendorCredit,
          where: vc.tenant_id == ^tenant_id,
          order_by: [desc: vc.credit_date, desc: vc.inserted_at],
          select: map(vc, ^attributes)
        ),
      row_mapper: &VendorCreditProjectionData.list_row/1
    }
  end

  defp scope_definition(:customers, tenant_id) do
    attributes = CustomerProjectionData.list_attributes()

    %{
      query:
        from(c in Customer,
          where: c.tenant_id == ^tenant_id,
          order_by: [asc: c.name, desc: c.inserted_at],
          select: map(c, ^attributes)
        ),
      row_mapper: &CustomerProjectionData.list_row/1
    }
  end

  defp scope_definition(:vendors, tenant_id) do
    attributes = VendorProjectionData.list_attributes()

    %{
      query:
        from(v in Vendor,
          where: v.tenant_id == ^tenant_id,
          order_by: [asc: v.name, desc: v.inserted_at],
          select: map(v, ^attributes)
        ),
      row_mapper: &VendorProjectionData.list_row/1
    }
  end

  defp scope_definition(:accounts, tenant_id) do
    attributes = AccountProjectionData.list_attributes()

    %{
      query:
        from(a in Account,
          left_join: parent in Account,
          on: parent.id == a.parent_account_id and parent.tenant_id == a.tenant_id,
          where: a.tenant_id == ^tenant_id,
          order_by: [asc: fragment("coalesce(?, '')", a.code), asc: a.name, desc: a.inserted_at],
          select: map(a, ^attributes),
          select_merge: %{parent_name: parent.name}
        ),
      row_mapper: &AccountProjectionData.list_row/1
    }
  end

  defp scope_definition(:sales_orders, tenant_id) do
    attributes = SalesOrderProjectionData.list_attributes()

    %{
      query:
        from(so in SalesOrder,
          left_join: customer in Customer,
          on: customer.id == so.customer_id and customer.tenant_id == so.tenant_id,
          where: so.tenant_id == ^tenant_id,
          order_by: [desc: so.issued_at, desc: so.inserted_at],
          select: map(so, ^attributes),
          select_merge: %{customer_name: customer.name}
        ),
      row_mapper: &SalesOrderProjectionData.list_row/1
    }
  end

  defp scope_definition(:items, tenant_id) do
    attributes = ItemProjectionData.list_attributes()

    %{
      query:
        from(i in Item,
          where: i.tenant_id == ^tenant_id,
          order_by: [asc: i.name, desc: i.inserted_at],
          select: map(i, ^attributes)
        ),
      row_mapper: &ItemProjectionData.list_row/1
    }
  end

  defp scope_definition(_, _tenant_id), do: nil
end
