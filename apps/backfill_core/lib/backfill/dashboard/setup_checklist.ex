# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Dashboard.SetupChecklist do
  @moduledoc """
  Computes dashboard setup indicators from the sources the caller may read.
  """

  import Ecto.Query

  alias Backfill.Permissions
  alias Backfill.Repo
  alias Backfill.Resources.Tenant

  alias Backfill.Resources.Finance.{
    Account,
    BankAccount
  }

  defmodule ChecklistItem do
    @moduledoc false
    defstruct [:key, :title, :description, :link, :completed]
  end

  defmodule Result do
    @moduledoc false
    defstruct [:items, :completed_count, :total_count]
  end

  @required_slots ~w(ar ap revenue cash bank expense)

  @doc "Returns the setup steps visible to the caller in the selected tenant."
  def compute(%Tenant{} = tenant, actor) do
    finance? = Permissions.permitted_in_tenant?(actor, tenant.id, "finance:read")
    banking? = Permissions.permitted_in_tenant?(actor, tenant.id, "banking:read")
    feeds = if banking?, do: bank_counts(tenant.id), else: %{bank: 0, cc: 0}

    items =
      cond do
        finance? ->
          gl = gl_counts(tenant.id)
          documents = document_counts(tenant.id)
          bank_link = if banking?, do: "/banking", else: "/ledger/accounts"

          [
            check_company_profile(tenant),
            check_chart_of_accounts(gl),
            check_account_slots(gl),
            check_bank_account(feeds.bank > 0 or gl.gl_bank > 0, bank_link),
            check_credit_card(feeds.cc > 0 or gl.gl_cc > 0, bank_link),
            check_customers(documents),
            check_items(documents),
            check_first_invoice(documents)
          ]

        banking? ->
          [
            check_bank_account(feeds.bank > 0, "/banking"),
            check_credit_card(feeds.cc > 0, "/banking")
          ]

        true ->
          []
      end

    %Result{
      items: items,
      total_count: length(items),
      completed_count: Enum.count(items, & &1.completed)
    }
  end

  defp gl_counts(tenant_id) do
    from(a in Account,
      where: a.tenant_id == ^tenant_id,
      select: %{
        active_accounts: count(fragment("CASE WHEN ? THEN 1 END", a.active)),
        filled_slots:
          fragment(
            "COUNT(DISTINCT CASE WHEN ? AND ? = ANY(?) THEN ? END)",
            a.active,
            a.slot,
            ^@required_slots,
            a.slot
          ),
        gl_bank:
          filter(
            count(a.id),
            a.active and (a.sub_type == "bank" or (is_nil(a.sub_type) and a.slot == "bank"))
          ),
        gl_cc:
          filter(
            count(a.id),
            a.active and
              (a.sub_type == "credit_card" or (is_nil(a.sub_type) and a.slot == "credit_card"))
          )
      }
    )
    |> Repo.one()
  end

  defp bank_counts(tenant_id) do
    from(ba in BankAccount,
      where: ba.tenant_id == ^tenant_id and ba.status == :active,
      select: %{
        bank: count(fragment("CASE WHEN ? != 'credit_card' THEN 1 END", ba.account_type)),
        cc: count(fragment("CASE WHEN ? = 'credit_card' THEN 1 END", ba.account_type))
      }
    )
    |> Repo.one()
  end

  defp document_counts(tenant_id) do
    %{rows: [[customer_count, item_count, invoice_count]]} =
      Repo.query!(
        """
        SELECT
          (SELECT count(*) FROM finance_customers WHERE tenant_id = $1),
          (SELECT count(*) FROM finance_items WHERE tenant_id = $1 AND active = true),
          (SELECT count(*) FROM finance_invoices WHERE tenant_id = $1)
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    %{
      customers: customer_count,
      items: item_count,
      invoices: invoice_count
    }
  end

  defp check_company_profile(%Tenant{} = tenant) do
    has_name = is_binary(tenant.name) and tenant.name != ""
    has_email = is_binary(tenant.email) and tenant.email != ""

    %ChecklistItem{
      key: :company_profile,
      title: "Complete company profile",
      description: "Add your company name and contact email",
      link: "/settings/general",
      completed: has_name and has_email
    }
  end

  defp check_chart_of_accounts(counts) do
    %ChecklistItem{
      key: :chart_of_accounts,
      title: "Set up chart of accounts",
      description: "Create GL accounts to categorize transactions",
      link: "/ledger/accounts",
      completed: counts.active_accounts > 0
    }
  end

  defp check_account_slots(counts) do
    %ChecklistItem{
      key: :account_slots,
      title: "Assign account slots",
      description: "Designate accounts for AR, AP, revenue, cash, bank, and expenses",
      link: "/ledger/accounts",
      completed: counts.filled_slots >= length(@required_slots)
    }
  end

  defp check_bank_account(completed, link) do
    %ChecklistItem{
      key: :bank_account,
      title: "Connect a bank account",
      description: "Link your checking or savings account",
      link: link,
      completed: completed
    }
  end

  defp check_credit_card(completed, link) do
    %ChecklistItem{
      key: :credit_card,
      title: "Connect a credit card",
      description: "Link your business credit card for expense tracking",
      link: link,
      completed: completed
    }
  end

  defp check_customers(counts) do
    %ChecklistItem{
      key: :customers,
      title: "Import or create customers",
      description: "Add your customers to start invoicing",
      link: "/customers",
      completed: counts.customers > 0
    }
  end

  defp check_items(counts) do
    %ChecklistItem{
      key: :items,
      title: "Set up products/items",
      description: "Define the products or services you sell",
      link: "/items",
      completed: counts.items > 0
    }
  end

  defp check_first_invoice(counts) do
    %ChecklistItem{
      key: :first_invoice,
      title: "Create your first invoice",
      description: "Send an invoice to get paid",
      link: "/invoices/new",
      completed: counts.invoices > 0
    }
  end
end
