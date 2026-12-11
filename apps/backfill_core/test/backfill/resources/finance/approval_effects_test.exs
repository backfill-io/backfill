# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.ApprovalEffectsTest do
  use Backfill.DataCase, async: true
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.{Actor, FinanceFixtures, TenantsFixtures}
  alias Backfill.Documents.{LinesPersistence, Versioning}
  alias Backfill.Domains.{Banking, Document, Ledger, Procurement}
  alias Backfill.Inbound.Finance.{BankTransferWorkflow, VendorBillWorkflow}
  alias Backfill.Resources.{CanonicalVersion, DocumentLine}
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.{AuditLogWorker, RunPoliciesWorker}

  @moduletag capture_log: true

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    actor =
      Actor.for_api_client(tenant,
        scopes: ["finance:read", "finance:write"],
        api_client_id: Ecto.UUID.generate(),
        api_client_name: "Reviewer"
      )

    opts = [tenant: tenant.id, actor: actor, authorize?: true]
    attrs = %{tenant_id: tenant.id, currency: "USD", total_amount: Decimal.new("25.00")}
    %{id: tenant.id, opts: opts, attrs: attrs}
  end

  test "a missing accounting date fails approval and leaves the submitted quote pending", ctx do
    quote = FinanceFixtures.create_quote!(ctx.attrs, ctx.opts)
    pending = Procurement.submit_quote!(quote, ctx.opts)

    assert {:error, error} =
             Procurement.approve_quote(pending, %{approved_by: "Reviewer"}, ctx.opts)

    assert Exception.message(error) =~ "must include a source accounting date"

    assert %{approval_status: :pending_approval, approved_by: nil, approved_at: nil} =
             Procurement.get_canonical_quote!(quote.id, ctx.opts)

    assert TenantRecords.count(ctx.id, CanonicalVersion) == 0
    refute_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.id})

    refute_enqueued(
      worker: AuditLogWorker,
      args: %{action: "quote.approve", resource_id: quote.id}
    )
  end

  test "a line copy failure rolls back the approval and keeps the previous version latest", ctx do
    order =
      FinanceFixtures.create_purchase_order!(
        Map.put(ctx.attrs, :issued_at, ~U[2026-01-10 00:00:00Z]),
        ctx.opts
      )

    {:ok, previous} = Versioning.create_version(order, "finance.purchase_order", ctx.id)
    # The original snapshot refers to a class that no longer resolves on copy.
    line = %{amount: order.total_amount, dimensions: %{"class_id" => Ecto.UUID.generate()}}

    assert {:ok, [_]} =
             LinesPersistence.persist_lines(ctx.id, order.id, previous.id, [line], ctx.opts)

    assert {:error, error} =
             Procurement.approve_purchase_order(order, %{approved_by: "Reviewer"}, ctx.opts)

    assert Exception.message(error) =~ "invalid_line_segment"

    assert %{approval_status: :draft, approved_by: nil, approved_at: nil} =
             Procurement.get_canonical_purchase_order!(order.id, ctx.opts)

    assert Document.get_latest_document_version!(order.id, ctx.opts).id == previous.id
    assert TenantRecords.count(ctx.id, CanonicalVersion) == 1
    assert TenantRecords.count(ctx.id, DocumentLine) == 1
    refute_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.id})

    refute_enqueued(
      worker: AuditLogWorker,
      args: %{action: "purchase_order.approve", resource_id: order.id}
    )
  end

  test "a failed correction enqueue rolls back status, version and lines before a successful retry",
       ctx do
    bill =
      FinanceFixtures.create_canonical_vendor_bill!(
        Map.merge(ctx.attrs, %{
          vendor_id: "vendor-1",
          bill_date: ~D[2026-01-10],
          source_id: Ecto.UUID.generate(),
          source_system: "test"
        }),
        ctx.opts
      )

    pending = Procurement.submit_vendor_bill!(bill, ctx.opts)
    line = %{description: "Office supplies", amount: bill.total_amount}
    payload = %{"lines" => [%{"description" => line.description, "amount" => "25.00"}]}

    {:ok, previous} =
      Versioning.create_version(bill, "finance.vendor_bill", ctx.id, payload_map: payload)

    assert {:ok, [_]} =
             LinesPersistence.persist_lines(ctx.id, bill.id, previous.id, [line], ctx.opts)

    assert {:error, error} =
             Procurement.approve_vendor_bill(
               pending,
               %{approved_by: "Reviewer"},
               fail_enqueue(ctx.opts)
             )

    assert Exception.message(error) =~ "policy_unavailable"

    assert %{approval_status: :pending_approval, approved_at: nil, approved_by: nil} =
             Procurement.get_canonical_vendor_bill!(bill.id, ctx.opts)

    assert Document.get_latest_document_version!(bill.id, ctx.opts).id == previous.id
    assert TenantRecords.count(ctx.id, CanonicalVersion) == 1
    assert TenantRecords.count(ctx.id, DocumentLine) == 1
    refute_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.id})

    refute_enqueued(
      worker: AuditLogWorker,
      args: %{action: "vendor_bill.approve", resource_id: bill.id}
    )

    assert {:ok, %{approved_by: "Reviewer"}} = VendorBillWorkflow.approve(pending, ctx.opts)
    version = Document.get_latest_document_version!(bill.id, ctx.opts)
    assert version.version_type == :correction
    assert version.parent_version_id == previous.id
    assert version.payload["lines"] == payload["lines"]
    assert version.payload["approval_status"] == "approved"

    assert {:ok, [%{description: "Office supplies"}]} =
             LinesPersistence.load_lines_for_version(version.id, ctx.id)

    assert_one_approval(ctx, "vendor_bill", bill.id, version)
  end

  test "bank transfer approval also requires its policy job and rejects stale retries", ctx do
    [from_account, to_account | _] = Ledger.list_canonical_accounts!(ctx.opts)

    transfer =
      Banking.create_bank_transfer!(
        %{
          tenant_id: ctx.id,
          from_account_id: from_account.id,
          to_account_id: to_account.id,
          transfer_date: ~D[2026-01-10],
          currency: "USD",
          amount: Decimal.new(25)
        },
        ctx.opts
      )

    assert {:error, error} =
             Banking.approve_bank_transfer(
               transfer,
               %{approved_by: "Reviewer"},
               fail_enqueue(ctx.opts)
             )

    assert Exception.message(error) =~ "policy_unavailable"

    assert %{status: :draft, approved_by: nil, approved_at: nil} =
             Banking.get_bank_transfer!(transfer.id, ctx.opts)

    assert TenantRecords.count(ctx.id, CanonicalVersion) == 0

    assert {:ok, %{status: :approved, approved_by: "Reviewer"}} =
             BankTransferWorkflow.approve(transfer, ctx.opts)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             Banking.approve_bank_transfer(transfer, %{approved_by: "second"}, ctx.opts)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             Banking.update_bank_transfer(transfer, %{amount: Decimal.new(45)}, ctx.opts)

    assert [version] = TenantRecords.all(ctx.id, CanonicalVersion)
    assert_one_approval(ctx, "bank_transfer", transfer.id, version)
  end

  defp fail_enqueue(opts) do
    Keyword.put(opts, :context, %{
      policy_enqueue_fun: fn _version, _tenant -> {:error, :policy_unavailable} end
    })
  end

  defp assert_one_approval(ctx, kind, id, version) do
    assert [%{args: %{"version_id" => version_id}}] =
             all_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.id})

    assert version_id == version.id

    assert [_] =
             all_enqueued(
               worker: AuditLogWorker,
               args: %{
                 action: "#{kind}.approve",
                 resource_id: id,
                 actor_id: ctx.opts[:actor].api_client_id
               }
             )
  end
end
