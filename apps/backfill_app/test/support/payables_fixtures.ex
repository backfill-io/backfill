# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Test.PayablesFixtures do
  @moduledoc false

  import BackfillWeb.Test.SettlementFixtures, only: [command: 3, command: 4]

  alias Backfill.Domains.{Ledger, Procurement}
  alias Backfill.Inbound.Finance.{VendorBillWorkflow, VendorCreditWorkflow}
  alias Backfill.TenantsFixtures

  def payables(%{tenant: tenant} = actor) do
    TenantsFixtures.create_default_chart(tenant.id)
    opts = [tenant: tenant.id, actor: actor]
    [expense] = Ledger.get_account_by_slot!("expense", opts)

    vendor =
      Ledger.create_canonical_vendor!(
        %{tenant_id: tenant.id, source_system: "manual", source_id: "returns", name: "Returns"},
        opts
      )

    ctx = %{actor: actor, vendor_id: vendor.id, account_id: expense.id}
    first = issue_bill(ctx, "BILL-3")
    second = issue_bill(ctx, "BILL-4")

    Map.merge(ctx, %{first: first, second: second})
  end

  def issue_bill(%{actor: actor} = ctx, number, overrides \\ %{}) do
    attrs =
      Map.merge(document(ctx, number, "50.00", "2027-03-01"), %{
        "bill_date" => "2027-03-01",
        "amount_paid" => "0.00",
        "amount_remaining" => "50.00",
        "payment_status" => "unpaid"
      })

    opts = command(actor, :create, ~D[2027-03-01])
    {:ok, bill} = VendorBillWorkflow.process(actor.tenant, Map.merge(attrs, overrides), opts)

    draft =
      Procurement.get_canonical_vendor_bill!(bill.document_id,
        tenant: actor.tenant.id,
        actor: actor
      )

    opts = command(actor, :post, ~D[2027-03-02], draft.id)
    {:ok, posted} = VendorBillWorkflow.process(actor.tenant, draft, opts)
    posted.id
  end

  def issue_credit(%{actor: actor} = ctx) do
    attrs =
      Map.merge(document(ctx, "VC-1", "30.00", "2027-03-03"), %{
        "credit_id" => "VC-1",
        "credit_date" => "2027-03-03",
        "approval_status" => "approved"
      })

    opts = command(actor, :create, ~D[2027-03-03])
    {:ok, credit} = VendorCreditWorkflow.process(actor.tenant, attrs, opts)

    Procurement.get_canonical_vendor_credit!(credit.document_id,
      tenant: actor.tenant.id,
      actor: actor
    )
  end

  defp document(ctx, number, amount, date) do
    %{
      "vendor_id" => ctx.vendor_id,
      "document_number" => number,
      "document_date" => date,
      "effective_date" => date,
      "currency" => "USD",
      "total_amount" => amount,
      "lines" => [
        %{
          "line_key" => "service",
          "line_ref" => "service",
          "line_type" => "service",
          "description" => "Maintenance",
          "account_id" => ctx.account_id,
          "quantity" => "1",
          "unit_amount" => amount,
          "amount" => amount
        }
      ]
    }
  end
end
