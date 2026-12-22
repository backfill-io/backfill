# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

# Invoked only by scripts/trial-financial-proposals with a disposable database.
alias Backfill.{AccountsFixtures, ApiClientsFixtures, TenantsFixtures}
alias Backfill.Domains.{Finance, Ledger}
alias BackfillWeb.Endpoint

[dir] = System.argv()
:test = Mix.env()
"backfill_proposal_trial" = Application.fetch_env!(:backfill_core, Backfill.Repo)[:database]
"backfill_app" = Application.fetch_env!(:backfill_core, Backfill.Repo)[:username]
endpoint = Application.fetch_env!(:backfill_app, Endpoint)
{127, 0, 0, 1} = endpoint[:http][:ip]
Application.put_env(:backfill_app, Endpoint, Keyword.put(endpoint, :server, true))
oban = Application.fetch_env!(:backfill_core, Oban)
Application.put_env(:backfill_core, Oban, Keyword.put(oban, :queues, policy_dispatch: 1))
Mix.Task.run("app.start")

tenant =
  TenantsFixtures.tenant_fixture(%{
    name: "Wavelength Labs",
    with_default_chart: true,
    posting_mode: :auto_post
  })

{:ok, tenant} =
  Backfill.Testing.StepAdapter.run("tenant.complete_onboarding", %{}, %{
    tenant: tenant,
    clock: DateTime.utc_now()
  })

{user, _, _, reviewer} = AccountsFixtures.admin_fixture(%{tenant: tenant, name: "Trial Reviewer"})
opts = Backfill.FinancialProposals.opts(reviewer)
[bank] = Ledger.get_account_by_slot!("bank", opts)
[income] = Ledger.get_account_by_slot!("revenue", opts)

customer =
  Finance.create_canonical_customer!(
    %{
      tenant_id: tenant.id,
      canonical: %{
        "source_system" => "manual",
        "source_id" => Ecto.UUID.generate(),
        "name" => "Cedar Studio",
        "currency" => "USD"
      }
    },
    opts
  )

client =
  ApiClientsFixtures.api_client_fixture(%{
    tenant: tenant,
    name: "Trial submitter",
    scopes: ["proposals:write", "finance:read"]
  })

env = [{"BACKFILL_PUBLIC_URL", Endpoint.url()}, {"BACKFILL_API_TOKEN", client.token}]

for file <- ["issued.pdf", "deposit.png"] do
  File.cp!(
    Path.join("apps/backfill_core/test/fixtures/financial_proposals", file),
    Path.join(dir, file)
  )
end

manifest = %{
  batch_id: "november-sample",
  invoices: [
    %{
      file: "issued.pdf",
      payload: %{
        customer_id: customer.id,
        document_number: "WL-1042",
        document_date: "2026-11-01",
        due_date: "2026-11-30",
        currency: "USD",
        total_amount: "825.00",
        lines: [%{description: "Design services", amount: "825.00", account_id: income.id}]
      }
    }
  ],
  payments: [
    %{
      file: "deposit.png",
      invoice_number: "WL-1042",
      payload: %{
        deposit_account_id: bank.id,
        payment_date: "2026-11-13",
        amount: "825.00",
        currency: "USD",
        reference: "ACH WL-1042"
      }
    }
  ]
}

path = Path.join(dir, "manifest.json")
File.write!(path, Jason.encode!(manifest, pretty: true))
helper = "scripts/financial_proposals.py"
{receipts, 0} = System.cmd("python3", [helper, path, "--submit"], env: env)
File.write!(Path.join(dir, "receipts.json"), receipts)

File.write!(
  Path.join(dir, "env"),
  Enum.map(env, fn {name, value} -> "export #{name}='#{value}'\n" end)
)

query = URI.encode_query(user_id: user.id, tenant_id: tenant.id, return_to: "/inbox?type=drafts")

IO.puts("""

Open this local trial link in your browser
#{Endpoint.url()}/__test__/session?#{query}

Select both drafts and choose Review selected. Check the PDF and screenshot,
then approve both. Invoice WL-1042 should show USD 825.00 paid and zero due.

In another terminal at the repository root you can check the receipts
  (source '#{dir}/env' && python3 #{helper} --status '#{dir}/receipts.json')

Press Ctrl+C here to stop the server and remove the trial database and files.
""")

Process.sleep(:infinity)
