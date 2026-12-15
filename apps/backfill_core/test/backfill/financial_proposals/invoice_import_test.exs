# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.InvoiceImportTest do
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.{AccountsFixtures, Actor, FinancialProposals, Repo, Tenants, TenantsFixtures}
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.FinancialProposals.InvoiceImport
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, LedgerMutationGroup}
  alias Backfill.Resources.Finance.Proposal
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.{InvoiceEmailWorker, RunPoliciesWorker}
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag sandbox_isolation: "REPEATABLE READ"

  setup tags do
    if tags[:production_shaped] do
      :ok = Sandbox.mode(Repo, :auto)
      on_exit(fn -> Sandbox.mode(Repo, :manual) end)
    else
      Backfill.DataCase.setup_sandbox(tags)
    end

    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, _, _, actor} = AccountsFixtures.admin_fixture(%{tenant: tenant})

    if tags[:production_shaped] do
      on_exit(fn ->
        TenantsFixtures.delete_committed_tenant!(tenant.id)
        Repo.delete!(user)
      end)
    end

    client =
      Actor.for_api_client(tenant,
        api_client_id: Ecto.UUID.generate(),
        scopes: ["proposals:write"]
      )

    opts = FinancialProposals.opts(actor)
    customer = customer!(actor, "Northwind")

    revenue =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "csv_upload",
          source_id: Ecto.UUID.generate(),
          name: "Consulting",
          type: "revenue",
          active: true
        },
        opts
      )

    line = %{
      "description" => "Project review",
      "account_id" => revenue.id,
      "amount" => "100.00",
      "quantity" => "2.5",
      "unit_price" => "40.00"
    }

    input = %{
      "customer_id" => customer.id,
      "document_number" => "INV-0042",
      "document_date" => "2026-09-01",
      "due_date" => "2026-10-01",
      "currency" => "USD",
      "total_amount" => "100.00",
      "lines" => [line]
    }

    %{
      tenant: tenant,
      actor: actor,
      client: client,
      opts: opts,
      revenue: revenue,
      input: input,
      item: line
    }
  end

  test "a scoped client can prepare a review without creating or delivering an invoice", ctx do
    input = %{ctx.input | "document_number" => " INV-0042 ", "currency" => "usd"}
    assert {:ok, payload, summary} = InvoiceImport.prepare(ctx.client, input)
    assert payload == ctx.input
    assert summary["customer_name"] == "Northwind"
    assert summary["invoice_number"] == "INV-0042"
    assert summary["account_names"][ctx.revenue.id] == ctx.revenue.name

    unscoped = %{ctx.client | scopes: ["finance:write"]}
    assert {:error, :forbidden} = InvoiceImport.prepare(unscoped, input)
    assert {:error, :forbidden} = InvoiceImport.commit(review(ctx), ctx.client)
    assert_no_invoice(ctx)
  end

  test "the review preserves repeated amount-only lines and rejects a changed total", ctx do
    item = ctx.item |> Map.drop(["quantity", "unit_price"]) |> Map.put("amount", "50.00")
    input = %{ctx.input | "lines" => [item, item]}
    assert {:ok, ^input, _} = InvoiceImport.prepare(ctx.client, input)

    assert {:error, {:invalid_proposal, _}} =
             InvoiceImport.prepare(ctx.client, %{input | "total_amount" => "50.00"})

    assert_no_invoice(ctx)
  end

  test "approval imports one unpaid invoice with the reviewer's identity and posts to the reviewed UUID",
       ctx do
    assert is_nil(ctx.revenue.code)
    proposal = review(ctx)
    assert {:ok, %{"state" => "imported"} = receipt} = InvoiceImport.commit(proposal, ctx.actor)
    assert [invoice] = Finance.list_canonical_invoices!(ctx.opts)
    assert invoice.id == receipt["document_id"]
    assert invoice.customer_id == ctx.input["customer_id"]
    assert invoice.source_system == "ui"
    assert invoice.document_number == "INV-0042"
    assert invoice.document_date == ~D[2026-09-01]
    assert invoice.due_date == ~D[2026-10-01]
    assert invoice.approval_status == :approved
    assert invoice.payment_status == :unpaid
    assert Decimal.equal?(invoice.amount_paid, 0)
    assert Decimal.equal?(invoice.balance_due, "100")
    assert Decimal.equal?(invoice.total_amount, "100")

    assert [version] = TenantRecords.all(ctx.tenant.id, CanonicalVersion)
    assert version.id == receipt["document_version_id"]
    assert version.payload["metadata"]["document_number"] == invoice.document_number
    assert version.payload["metadata"]["financial_proposal_id"] == proposal.id
    assert [line] = version.payload["lines"]
    assert line["account_id"] == ctx.revenue.id
    assert Decimal.equal?(line["quantity"], "2.5")
    assert Decimal.equal?(line["unit_amount"], "40")
    assert [mutation] = TenantRecords.all(ctx.tenant.id, CanonicalMutation)
    assert mutation.id == receipt["mutation_id"]
    assert mutation.result_version_id == version.id
    assert mutation.operation == :create
    assert [group] = TenantRecords.all(ctx.tenant.id, LedgerMutationGroup)
    assert mutation.mutation_group_id == group.id
    assert group.initiator_kind == :user
    assert group.actor_id == ctx.actor.user.id

    assert [job] = all_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.tenant.id})
    assert :ok = RunPoliciesWorker.perform(job)
    assert :ok = RunPoliciesWorker.perform(job)

    assert [%{status: :posted, lines: lines}] =
             Ledger.list_journal_entries!(ctx.opts ++ [load: [:lines]])

    assert [ar] = Ledger.get_account_by_slot!("ar", ctx.opts)
    assert length(lines) == 2
    assert Enum.any?(lines, &(&1.account_id == ar.id and Decimal.equal?(&1.debit_amount, "100")))

    assert Enum.any?(
             lines,
             &(&1.account_id == ctx.revenue.id and Decimal.equal?(&1.credit_amount, "100"))
           )

    refute_enqueued(worker: InvoiceEmailWorker, args: %{tenant_id: ctx.tenant.id})
  end

  test "an approval requirement enabled after preparation keeps the invoice pending", ctx do
    proposal = review(ctx)

    assert {:ok, _} =
             Tenants.update_tenant(ctx.tenant, %{approval_settings: %{"invoice" => true}},
               actor: ctx.actor
             )

    assert {:ok, %{"posting" => "pending_approval"}} = InvoiceImport.commit(proposal, ctx.actor)
    assert [%{approval_status: :pending_approval}] = Finance.list_canonical_invoices!(ctx.opts)
    assert [job] = all_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.tenant.id})
    assert :ok = RunPoliciesWorker.perform(job)
    assert Ledger.list_journal_entries!(ctx.opts) == []
  end

  test "closing the books blocks both an existing review and new imports for that period", ctx do
    proposal = review(ctx)

    assert {:ok, _} =
             Tenants.set_closing_date(ctx.tenant, %{books_closed_through: ~D[2026-09-01]},
               actor: ctx.actor
             )

    assert {:error, :stale_proposal} = InvoiceImport.commit(proposal, ctx.actor)
    assert {:error, {:invalid_proposal, _}} = InvoiceImport.prepare(ctx.client, ctx.input)
    assert_no_invoice(ctx)
  end

  test "rejects unsupported terms, malformed amounts, mismatched math and invalid references",
       ctx do
    [cash] = Ledger.get_account_by_slot!("cash", ctx.opts)
    line = ctx.item

    for invalid <- [
          Map.put(ctx.input, "status", "paid"),
          Map.put(ctx.input, "tax_amount", "10"),
          Map.put(ctx.input, "send_email", "true"),
          %{ctx.input | "document_number" => "  "},
          %{ctx.input | "document_date" => "2026-02-31"},
          %{ctx.input | "document_date" => "+2026-09-01"},
          %{ctx.input | "due_date" => "2026-08-30"},
          %{ctx.input | "due_date" => nil},
          %{ctx.input | "currency" => "EUR"},
          %{ctx.input | "currency" => "ZZZ"},
          %{ctx.input | "currency" => nil},
          %{ctx.input | "customer_id" => Ecto.UUID.generate()},
          %{ctx.input | "total_amount" => "99.99"},
          %{ctx.input | "total_amount" => 100},
          %{ctx.input | "lines" => []},
          %{ctx.input | "lines" => [nil]},
          %{ctx.input | "lines" => [%{line | "quantity" => "3"}]},
          %{ctx.input | "lines" => [Map.delete(line, "unit_price")]},
          %{ctx.input | "lines" => [Map.put(line, "discount", "1")]},
          %{ctx.input | "lines" => [%{line | "account_id" => cash.id}]},
          %{ctx.input | "lines" => [%{line | "account_id" => "4000"}]}
        ] do
      assert {:error, {:invalid_proposal, _}} = InvoiceImport.prepare(ctx.client, invalid)
    end

    for amount <- ["-1", "0", "NaN", "Infinity", "1e9999999", "10.001"] do
      bare = Map.drop(line, ["quantity", "unit_price"])
      invalid = %{ctx.input | "total_amount" => amount, "lines" => [%{bare | "amount" => amount}]}
      assert {:error, {:invalid_proposal, _}} = InvoiceImport.prepare(ctx.client, invalid)
    end

    assert_no_invoice(ctx)
  end

  test "the customer and accounts must still match the reviewed company and revision", ctx do
    {_, _, _, outsider} = AccountsFixtures.admin_fixture()
    foreign = customer!(outsider, "Northwind")
    other_input = %{ctx.input | "customer_id" => foreign.id}
    assert {:error, {:invalid_proposal, _}} = InvoiceImport.prepare(ctx.client, other_input)

    original = review(ctx)
    assert {:error, :forbidden} = InvoiceImport.commit(original, outsider)
    changed = customer!(ctx.actor, "Changed name")
    assert changed.id == ctx.input["customer_id"]
    assert {:error, :stale_proposal} = InvoiceImport.commit(original, ctx.actor)

    updated = review(ctx)
    Ledger.update_canonical_account!(ctx.revenue, %{active: false}, ctx.opts)
    assert {:error, :stale_proposal} = InvoiceImport.commit(updated, ctx.actor)
    assert {:error, {:invalid_proposal, _}} = InvoiceImport.prepare(ctx.client, ctx.input)
    assert_no_invoice(ctx)
  end

  test "a matching number recorded through another source blocks staging and approval", ctx do
    proposal = review(ctx)

    other = %{
      "invoice_id" => "inv-0042",
      "status" => "open",
      "total_amount" => "100",
      "currency" => "USD",
      "issued_at" => "2026-09-01T00:00:00Z",
      "lines" => [Map.merge(ctx.item, %{"line_key" => "consulting", "line_type" => "service"})]
    }

    opts = FinancialProposals.workflow_opts(ctx.actor, :create, Ecto.UUID.generate())
    opts = put_in(opts, [:actor_provenance, :surface], :api)
    assert {:ok, existing} = InvoiceWorkflow.process(ctx.tenant, other, opts)
    assert {:error, :duplicate_invoice} = InvoiceImport.prepare(ctx.client, ctx.input)
    assert {:error, :duplicate_invoice} = InvoiceImport.commit(proposal, ctx.actor)
    assert [invoice] = Finance.list_canonical_invoices!(ctx.opts)
    assert invoice.id == existing.document_id
    assert TenantRecords.count(ctx.tenant.id, CanonicalVersion) == 1
  end

  @tag :production_shaped
  test "distinct reviews for one number serialize across committed database connections", ctx do
    proposals = [review(ctx), review(ctx)]

    results =
      proposals
      |> Task.async_stream(&InvoiceImport.commit(&1, ctx.actor),
        max_concurrency: 2,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:error, :duplicate_invoice} in results
    assert [_] = Finance.list_canonical_invoices!(ctx.opts)
    assert TenantRecords.count(ctx.tenant.id, CanonicalMutation) == 1
    assert TenantRecords.count(ctx.tenant.id, CanonicalVersion) == 1
    assert [_] = all_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.tenant.id})
  end

  defp review(ctx) do
    {:ok, payload, result} = InvoiceImport.prepare(ctx.client, ctx.input)

    %Proposal{
      id: Ecto.UUID.generate(),
      tenant_id: ctx.tenant.id,
      api_client_id: ctx.client.api_client_id,
      origin: :api,
      status: :draft,
      kind: :invoice_import,
      command_key: Ecto.UUID.generate(),
      digest: FinancialProposals.digest(payload),
      payload: payload,
      result: result
    }
  end

  defp customer!(actor, name) do
    Finance.create_canonical_customer!(
      %{
        tenant_id: actor.tenant.id,
        canonical: %{
          "name" => name,
          "connection_id" => ConnectionDefaults.ensure_api_connection_id!(actor.tenant),
          "source_system" => "api",
          "source_id" => "customer-#{actor.tenant.id}",
          "currency" => "USD"
        }
      },
      FinancialProposals.opts(actor)
    )
  end

  defp assert_no_invoice(ctx) do
    assert Finance.list_canonical_invoices!(ctx.opts) == []
    assert TenantRecords.count(ctx.tenant.id, CanonicalVersion) == 0
    assert TenantRecords.count(ctx.tenant.id, CanonicalMutation) == 0
    refute_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.tenant.id})
    refute_enqueued(worker: InvoiceEmailWorker, args: %{tenant_id: ctx.tenant.id})
  end
end
