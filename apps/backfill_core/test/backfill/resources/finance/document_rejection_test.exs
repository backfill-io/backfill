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

    test "#{documents} can only be rejected while pending and stale drafts cannot resubmit" do
      tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      now = DateTime.utc_now()
      id = Ecto.UUID.generate()

      attrs =
        Map.merge(@attrs, %{
          id: id,
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: id,
          currency: "USD",
          approval_status: :draft,
          inserted_at: now,
          updated_at: now
        })

      TenantRecords.insert_all(tenant.id, @resource, [attrs])

      reader = Actor.for_api_client(tenant, scopes: ["finance:read"])
      writer = Actor.for_api_client(tenant, scopes: ["finance:write"])
      opts = [tenant: tenant.id, actor: writer, authorize?: true]
      draft = Ash.get!(@resource, id, tenant: tenant.id, actor: reader, authorize?: true)
      submit = if @resource == Finance.Expense, do: :submit, else: :submit_for_approval
      submit_opts = Keyword.put(opts, :action, submit)

      assert {:ok, %{approval_status: :pending_approval} = pending} =
               Ash.update(draft, %{}, submit_opts)

      assert pending.submitted_at

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Ash.update(draft, %{}, submit_opts)

      reject_opts = Keyword.put(opts, :action, :reject)

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.update(pending, %{}, Keyword.put(reject_opts, :actor, reader))

      assert {:ok, %{approval_status: :rejected}} = Ash.update(pending, %{}, reject_opts)

      message = "can only reject pending #{@documents}, got: rejected"

      assert {:error,
              %Ash.Error.Invalid{
                errors: [
                  %Ash.Error.Changes.InvalidAttribute{
                    field: :approval_status,
                    message: ^message
                  }
                ]
              }} = Ash.update(pending, %{}, reject_opts)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Ash.update(
                 pending,
                 %{approved_by: "reviewer"},
                 Keyword.put(opts, :action, :approve)
               )

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Ash.update(draft, %{}, submit_opts)

      saved = TenantRecords.get!(tenant.id, @resource, id)
      assert saved.approval_status == :rejected
      assert saved.submitted_at == pending.submitted_at
      assert is_nil(saved.approved_by)
    end
  end
end
