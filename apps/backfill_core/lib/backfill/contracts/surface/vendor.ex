# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.Vendor do
  @moduledoc """
  Data contract for the Vendor canonical object.
  """
  use Backfill.Contracts.Schema

  contract do
    field(:vendor_id, :string,
      required: true,
      identity: true,
      source: :source_id,
      label: "Vendor ID"
    )

    field(:name, :string, required: true, label: "Name", sortable: true)
    field(:email, :string, label: "Email", sortable: true)
    field(:phone, :string, label: "Phone")
    field(:currency, :string, default: "USD", label: "Currency")
    field(:company_name, :string, label: "Company", sortable: true)
    field(:default_expense_account_id, :uuid, label: "Default Expense Account ID")
    field(:accounts_payable_account_id, :uuid, label: "Accounts Payable Account ID")
    field(:category_ids, {:array, :string}, label: "Category IDs")
    field(:address, :map, composite: true, label: "Address")

    field(:tax_ids, {:array, :map},
      label: "Tax IDs",
      doc:
        "Government-issued tax identifiers for the vendor, such as US EIN, SSN, or ITIN (used for 1099 reporting), or country-specific VAT, GST, or ABN registrations."
    )

    field(:source_system, :string, system: true, label: "Source", sortable: true)
    # Preserve omission on API syncs. New vendors get the resource default.
    field(:metadata, :map)
  end
end
