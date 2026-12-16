# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Attachments.RecordTypes do
  @moduledoc """
  Centralized registry mapping `record_type` strings to their Ash resource
  modules, permissions, labels, icons, and URL paths.

  Used by:
  - `VerifyOwnerAccess` change/preparation (module + write permission lookup)
  - File Cabinet (labels, icons, paths)
  - Replaces scattered hardcodes in link_resolver and files_live
  """

  alias Backfill.Platform.AppRoutes

  alias Backfill.Resources.Finance.{
    Invoice,
    Expense,
    JournalEntry,
    VendorBill,
    PurchaseOrder,
    Quote,
    SalesReceipt,
    CreditMemo,
    VendorCredit,
    BankTransfer
  }

  @type record_type :: String.t()

  @record_types %{
    "invoice" => %{
      module: Invoice,
      write_perm: "finance:write",
      label: "Invoice",
      icon: "hero-document-currency-dollar"
    },
    "expense" => %{
      module: Expense,
      write_perm: "finance:write",
      label: "Expense",
      icon: "hero-receipt-percent"
    },
    "journal_entry" => %{
      module: JournalEntry,
      write_perm: "finance:write",
      label: "Journal Entry",
      icon: "hero-book-open"
    },
    "vendor_bill" => %{
      module: VendorBill,
      write_perm: "finance:write",
      label: "Vendor Bill",
      icon: "hero-document-text"
    },
    "purchase_order" => %{
      module: PurchaseOrder,
      write_perm: "finance:write",
      label: "Purchase Order",
      icon: "hero-clipboard-document-list"
    },
    "quote" => %{
      module: Quote,
      write_perm: "finance:write",
      label: "Quote",
      icon: "hero-document-check"
    },
    "sales_receipt" => %{
      module: SalesReceipt,
      write_perm: "finance:write",
      label: "Sales Receipt",
      icon: "hero-receipt-refund"
    },
    "credit_memo" => %{
      module: CreditMemo,
      write_perm: "finance:write",
      label: "Credit Memo",
      icon: "hero-document-minus"
    },
    "vendor_credit" => %{
      module: VendorCredit,
      write_perm: "finance:write",
      label: "Vendor Credit",
      icon: "hero-document-plus"
    },
    "bank_transfer" => %{
      module: BankTransfer,
      write_perm: "banking:write",
      label: "Bank Transfer",
      icon: "hero-arrows-right-left"
    }
  }

  @doc "Returns the Ash resource module and write permission for a record type."
  @spec resource_and_write_perm(record_type()) :: {module(), String.t()}
  def resource_and_write_perm(type) when is_map_key(@record_types, type) do
    entry = Map.fetch!(@record_types, type)
    {entry.module, entry.write_perm}
  end

  @doc "Returns just the Ash resource module for a record type."
  @spec resource_module(record_type()) :: module()
  def resource_module(type) do
    elem(resource_and_write_perm(type), 0)
  end

  @doc "Returns the human-readable label for a record type."
  @spec label(record_type()) :: String.t()
  def label(type) when is_map_key(@record_types, type) do
    Map.fetch!(@record_types, type).label
  end

  @doc "Returns the Heroicon name for a record type."
  @spec icon(record_type()) :: String.t()
  def icon(type) when is_map_key(@record_types, type) do
    Map.fetch!(@record_types, type).icon
  end

  @doc "Returns the URL path for a record of the given type."
  @spec path(record_type(), String.t()) :: String.t()
  def path("invoice", id), do: "/invoices/#{id}"
  def path("expense", id), do: "/expenses/#{id}"
  def path("journal_entry", id), do: AppRoutes.path!(:journal_entry, id: id)
  def path("vendor_bill", id), do: "/vendor-bills/#{id}"
  def path("purchase_order", id), do: "/purchase-orders/#{id}"
  def path("quote", id), do: "/quotes/#{id}"
  def path("sales_receipt", id), do: "/sales-receipts/#{id}"
  def path("credit_memo", id), do: "/credit-memos/#{id}"
  def path("vendor_credit", id), do: "/vendor-credits/#{id}"
  def path("bank_transfer", id), do: "/transfers/#{id}"

  @doc "Returns all supported record type strings."
  @spec all_types() :: [record_type()]
  def all_types, do: Map.keys(@record_types)

  @doc "Returns true if the given string is a valid record type."
  @spec valid_type?(String.t()) :: boolean()
  def valid_type?(type), do: is_map_key(@record_types, type)
end
