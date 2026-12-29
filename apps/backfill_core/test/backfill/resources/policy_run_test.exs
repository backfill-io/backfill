# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.PolicyRunTest do
  use Backfill.DataCase, async: true

  alias AshStateMachine.Errors.NoMatchingTransition
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.Workflow
  alias Backfill.FinanceFixtures
  alias Backfill.Policies.Registry
  alias Backfill.TenantsFixtures

  test "a late failure from a running worker cannot overwrite a superseded policy run" do
    tenant = TenantsFixtures.tenant_fixture()
    opts = [tenant: tenant.id, authorize?: false]
    pending = create_policy_run!(tenant.id, opts)
    running = Workflow.run_policy_run!(pending, opts)
    assert running.status == :running

    assert %{status: :superseded} = Workflow.supersede_policy_run!(running, opts)

    assert {:error, %Ash.Error.Invalid{errors: [error]}} =
             Workflow.fail_policy_run(running, %{error: %{"message" => "timeout"}}, opts)

    assert %NoMatchingTransition{action: :fail, old_state: :superseded, target: :failed} = error
    assert %{status: :superseded, error: nil} = Workflow.read_one_policy_run!(running.id, opts)
  end

  defp create_policy_run!(tenant_id, opts) do
    invoice =
      FinanceFixtures.create_canonical_invoice!(
        %{
          tenant_id: tenant_id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          document_type: "finance.invoice",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          document_date: ~D[2026-01-15]
        },
        opts
      )

    {:ok, version} = Versioning.create_version(invoice, "finance.invoice", tenant_id)

    Workflow.create_policy_run!(
      %{
        tenant_id: tenant_id,
        policy_id: Registry.invoice_to_journal_policy_id(),
        canonical_document_version_id: version.id,
        canonical_document_id: invoice.id,
        manifest_hash: String.duplicate("a", 64),
        posting_mode: :auto_post
      },
      opts
    )
  end
end
