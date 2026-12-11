# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.OrderApprovalTest do
  use Backfill.DataCase, async: true
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.{Actor, FinanceFixtures, TenantsFixtures}
  alias Backfill.Domains.Procurement
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.{AuditLogWorker, RunPoliciesWorker}

  @moduletag capture_log: true

  setup do
    tenant = TenantsFixtures.tenant_fixture()

    actor =
      Actor.for_api_client(tenant,
        scopes: ["finance:read", "finance:write"],
        api_client_id: Ecto.UUID.generate()
      )

    opts = [tenant: tenant.id, actor: actor, authorize?: true]

    attrs = %{
      tenant_id: tenant.id,
      currency: "USD",
      total_amount: Decimal.new("25.00"),
      document_number: "ORD-123",
      issued_at: ~U[2026-01-10 00:00:00Z],
      metadata: %{"reference" => "parts"}
    }

    %{tenant: tenant, opts: opts, attrs: attrs}
  end

  for kind <- [:purchase_order, :quote] do
    @kind kind

    test "#{kind} submission and approval commit once with the original actor and payload", ctx do
      order = create_order(@kind, ctx.attrs, ctx.opts)
      assert {:ok, approved} = Procurement.submit_and_approve_order(order, "auto", ctx.opts)
      assert approved.approval_status == :approved
      assert approved.submitted_at
      assert approved.approved_at
      assert approved.approved_by == "auto"

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Procurement.submit_and_approve_order(order, "other", ctx.opts)

      assert [version] = TenantRecords.all(ctx.tenant.id, CanonicalVersion)
      assert version.document_id == order.id
      assert version.document_type == "finance.#{@kind}"
      assert version.version_type == :initial
      assert version.payload["id"] == order.source_id
      assert version.payload["document_number"] == order.document_number
      assert version.payload["metadata"] == order.metadata
      assert_order_status(@kind, version.payload)

      assert [_] =
               all_enqueued(
                 worker: RunPoliciesWorker,
                 args: %{tenant_id: ctx.tenant.id, version_id: version.id}
               )

      for action <- ["submit_for_approval", "approve"] do
        assert [_] =
                 all_enqueued(
                   worker: AuditLogWorker,
                   args: %{
                     action: "#{@kind}.#{action}",
                     resource_id: order.id,
                     actor_id: ctx.opts[:actor].api_client_id
                   }
                 )
      end
    end

    test "#{kind} approval failure rolls back submission, timestamps, version and audit notifications",
         ctx do
      order = create_order(@kind, Map.delete(ctx.attrs, :issued_at), ctx.opts)
      assert {:error, error} = Procurement.submit_and_approve_order(order, "auto", ctx.opts)
      assert Exception.message(error) =~ "must include a source accounting date"

      saved = TenantRecords.get!(ctx.tenant.id, order.__struct__, order.id)
      assert saved.approval_status == :draft
      assert is_nil(saved.submitted_at)
      assert is_nil(saved.approved_at)
      assert is_nil(saved.approved_by)
      assert TenantRecords.count(ctx.tenant.id, CanonicalVersion) == 0
      refute_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.tenant.id})

      for action <- ["submit_for_approval", "approve"] do
        refute_enqueued(
          worker: AuditLogWorker,
          args: %{action: "#{@kind}.#{action}", resource_id: order.id}
        )
      end
    end
  end

  test "returning notifications includes both actions and still completes approval", ctx do
    order = create_order(:purchase_order, ctx.attrs, ctx.opts)
    opts = Keyword.put(ctx.opts, :return_notifications?, true)

    assert {:ok, %{approval_status: :approved}, notifications} =
             Procurement.submit_and_approve_order(order, "auto", opts)

    actions =
      for %{data: %{id: id}, action: action} <- notifications, id == order.id, do: action.name

    assert Enum.sort(actions) == [:approve, :submit_for_approval]

    assert %{approval_status: :approved, approved_by: "auto"} =
             Procurement.get_canonical_purchase_order!(order.id, ctx.opts)
  end

  test "a read-only actor cannot submit or approve an order", ctx do
    order = create_order(:purchase_order, ctx.attrs, ctx.opts)
    reader = Actor.for_api_client(ctx.tenant, scopes: ["finance:read"])

    assert {:error, %Ash.Error.Forbidden{}} =
             Procurement.submit_and_approve_order(
               order,
               "auto",
               Keyword.put(ctx.opts, :actor, reader)
             )

    assert %{approval_status: :draft, submitted_at: nil} =
             Procurement.get_canonical_purchase_order!(order.id, ctx.opts)

    assert TenantRecords.count(ctx.tenant.id, CanonicalVersion) == 0
  end

  defp create_order(:purchase_order, attrs, opts),
    do: FinanceFixtures.create_purchase_order!(attrs, opts)

  defp create_order(:quote, attrs, opts), do: FinanceFixtures.create_quote!(attrs, opts)

  defp assert_order_status(:purchase_order, payload), do: assert(payload["status"] == "approved")

  defp assert_order_status(:quote, payload) do
    assert payload["status"] == "draft"
    assert payload["approval_status"] == "approved"
  end
end
