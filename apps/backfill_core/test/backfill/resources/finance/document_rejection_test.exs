# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.DocumentRejectionTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Resources.Finance
  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords

  for {resource, documents, extra_attrs} <- [
        {Finance.CreditMemo, "credit memos", %{total_amount: Decimal.new(1)}},
        {Finance.Expense, "expenses", %{amount: Decimal.new(1), expense_date: ~D[2026-01-03]}},
        {Finance.Invoice, "invoices",
         %{total_amount: Decimal.new(1), document_type: "finance.invoice"}},
        {Finance.PurchaseOrder, "purchase orders", %{total_amount: Decimal.new(1)}},
        {Finance.Quote, "quotes", %{total_amount: Decimal.new(1)}},
        {Finance.SalesReceipt, "sales receipts", %{total_amount: Decimal.new(1)}},
        {Finance.VendorBill, "vendor bills",
         %{total_amount: Decimal.new(1), vendor_id: "vendor-1"}},
        {Finance.VendorCredit, "vendor credits", %{total_amount: Decimal.new(1)}}
      ] do
    @resource resource
    @attrs extra_attrs
    @documents documents

    test "only pending #{documents} can be rejected" do
      tenant = TenantsFixtures.tenant_fixture()
      now = DateTime.utc_now()
      id = Ecto.UUID.generate()

      attrs =
        Map.merge(@attrs, %{
          id: id,
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: id,
          currency: "USD",
          approval_status: :pending_approval,
          inserted_at: now,
          updated_at: now
        })

      TenantRecords.insert_all(tenant.id, @resource, [attrs])

      writer = Actor.for_api_client(tenant, scopes: ["finance:write"])
      opts = [action: :reject, tenant: tenant.id, actor: writer, authorize?: true]
      pending = Ash.get!(@resource, id, tenant: tenant.id)
      assert {:ok, %{approval_status: :rejected}} = Ash.update(pending, %{}, opts)

      message = "can only reject pending #{@documents}, got: rejected"

      assert {:error,
              %Ash.Error.Invalid{
                errors: [
                  %Ash.Error.Changes.InvalidAttribute{
                    field: :approval_status,
                    message: ^message
                  }
                ]
              }} = Ash.update(pending, %{}, opts)
    end
  end
end
