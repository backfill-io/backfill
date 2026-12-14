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
    %{
      query:
        from(q in Quote,
          where: q.tenant_id == ^tenant_id,
          order_by: [desc: q.issued_at, desc: q.inserted_at],
          select: %{
            source_id: q.source_id,
            document_number: q.document_number,
            customer_id: q.customer_id,
            customer_name: q.customer_name,
            status: q.status,
            approval_status: q.approval_status,
            currency: q.currency,
            total_amount: q.total_amount,
            issued_at: q.issued_at,
            expires_at: q.expires_at,
            source_system: q.source_system
          }
        ),
      row_mapper: &QuoteProjectionData.list_row/1
    }
  end

  defp scope_definition(:purchase_orders, tenant_id) do
    %{
      query:
        from(po in PurchaseOrder,
          where: po.tenant_id == ^tenant_id,
          order_by: [desc: po.issued_at, desc: po.inserted_at],
          select: %{
            source_id: po.source_id,
            document_number: po.document_number,
            vendor_id: po.vendor_id,
            vendor_name: po.vendor_name,
            approval_status: po.approval_status,
            currency: po.currency,
            total_amount: po.total_amount,
            issued_at: po.issued_at,
            expected_date: po.expected_date,
            source_system: po.source_system
          }
        ),
      row_mapper: &PurchaseOrderProjectionData.list_row/1
    }
  end

  defp scope_definition(:vendor_credits, tenant_id) do
    %{
      query:
        from(vc in VendorCredit,
          where: vc.tenant_id == ^tenant_id,
          order_by: [desc: vc.credit_date, desc: vc.inserted_at],
          select: %{
            source_id: vc.source_id,
            document_number: vc.document_number,
            vendor_id: vc.vendor_id,
            vendor_name: vc.vendor_name,
            approval_status: vc.approval_status,
            application_status: vc.application_status,
            currency: vc.currency,
            total_amount: vc.total_amount,
            amount_remaining: vc.amount_remaining,
            credit_date: vc.credit_date,
            source_system: vc.source_system
          }
        ),
      row_mapper: &VendorCreditProjectionData.list_row/1
    }
  end

  defp scope_definition(:customers, tenant_id) do
    %{
      query:
        from(c in Customer,
          where: c.tenant_id == ^tenant_id,
          order_by: [asc: c.name, desc: c.inserted_at],
          select: %{
            id: c.id,
            name: c.name,
            email: c.email,
            company_name: c.company_name,
            phone: c.phone,
            currency: c.currency,
            credit_limit: c.credit_limit,
            sales_rep_id: c.sales_rep_id,
            price_level_id: c.price_level_id,
            category_ids: c.category_ids,
            source_system: c.source_system,
            source_id: c.source_id
          }
        ),
      row_mapper: &CustomerProjectionData.list_row/1
    }
  end

  defp scope_definition(:vendors, tenant_id) do
    %{
      query:
        from(v in Vendor,
          where: v.tenant_id == ^tenant_id,
          order_by: [asc: v.name, desc: v.inserted_at],
          select: %{
            id: v.id,
            name: v.name,
            email: v.email,
            company_name: v.company_name,
            phone: v.phone,
            currency: v.currency,
            default_expense_account_id: v.default_expense_account_id,
            accounts_payable_account_id: v.accounts_payable_account_id,
            category_ids: v.category_ids,
            source_system: v.source_system,
            source_id: v.source_id
          }
        ),
      row_mapper: &VendorProjectionData.list_row/1
    }
  end

  defp scope_definition(:accounts, tenant_id) do
    %{
      query:
        from(a in Account,
          left_join: parent in Account,
          on: parent.id == a.parent_account_id and parent.tenant_id == a.tenant_id,
          where: a.tenant_id == ^tenant_id,
          order_by: [asc: fragment("coalesce(?, '')", a.code), asc: a.name, desc: a.inserted_at],
          select: %{
            id: a.id,
            source_id: a.source_id,
            name: a.name,
            code: a.code,
            type: a.type,
            sub_type: a.sub_type,
            slot: a.slot,
            subsidiary_id: a.subsidiary_id,
            description: a.description,
            active: a.active,
            parent_name: parent.name,
            source_system: a.source_system
          }
        ),
      row_mapper: &AccountProjectionData.list_row/1
    }
  end

  defp scope_definition(:sales_orders, tenant_id) do
    %{
      query:
        from(so in SalesOrder,
          left_join: customer in Customer,
          on: customer.id == so.customer_id and customer.tenant_id == so.tenant_id,
          where: so.tenant_id == ^tenant_id,
          order_by: [desc: so.issued_at, desc: so.inserted_at],
          select: %{
            id: so.id,
            source_id: so.source_id,
            document_number: so.document_number,
            customer_id: so.customer_id,
            customer_name: customer.name,
            status: so.status,
            approval_status: so.approval_status,
            currency: so.currency,
            total_amount: so.total_amount,
            issued_at: so.issued_at,
            source_system: so.source_system
          }
        ),
      row_mapper: &SalesOrderProjectionData.list_row/1
    }
  end

  defp scope_definition(:items, tenant_id) do
    %{
      query:
        from(i in Item,
          where: i.tenant_id == ^tenant_id,
          order_by: [asc: i.name, desc: i.inserted_at],
          select: %{
            source_id: i.source_id,
            name: i.name,
            description: i.description,
            sku: i.sku,
            item_type: i.item_type,
            type: i.type,
            unit_price: i.unit_price,
            preferred_vendor_id: i.preferred_vendor_id,
            class_id: i.class_id,
            subsidiary_id: i.subsidiary_id,
            locations: i.locations,
            source_system: i.source_system,
            active: i.active
          }
        ),
      row_mapper: &ItemProjectionData.list_row/1
    }
  end

  defp scope_definition(_, _tenant_id), do: nil
end
