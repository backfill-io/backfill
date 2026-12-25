# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.BookkeepingAccess do
  @moduledoc """
  A restricted API key can perform one validated operation per request.
  No operator scope implies finance or ledger write permission. The API
  checks the grant on each designated route before replay. Ash
  still checks tenant ownership and restricts the underlying resource actions.
  """

  alias Backfill.Actor
  alias Backfill.Finance.BankTransactionMutationService
  alias Backfill.FinancialProposals.ReviewAccess

  alias Backfill.Resources.Finance.{
    BankTransaction,
    Invoice,
    JournalEntry,
    JournalEntryLine,
    Payment
  }

  alias Backfill.Resources.{CanonicalVersion, DocumentEdge, Upload}

  @operations %{
    invoice_create: {"receivables:write", [{Invoice, :ingest_invoice}]},
    invoice_submit: {"receivables:write", [{Invoice, :submit_for_approval}]},
    invoice_post: {"receivables:write", [{Invoice, :submit_for_approval}, {Invoice, :approve}]},
    invoice_pdf:
      {"receivables:write",
       [
         {Invoice, :attach_file},
         {Upload, :create},
         {Upload, :mark_uploaded},
         {Upload, :mark_committed}
       ]},
    payment_create: {"receivables:write", [{Payment, :ingest}, {Invoice, :update_balance}]},
    journal_create:
      {"journals:create",
       [{JournalEntry, :create}, {JournalEntryLine, :create}, {JournalEntry, :manual_post}]},
    bank_expenses: {"banking:categorize", [{BankTransaction, :categorize}]}
  }

  def required_scopes(:invoice_deposit),
    do: ~w(finance:read banking:read banking:apply_payment)

  def required_scopes(:invoice_approve), do: ~w(finance:read receivables:approve)

  def required_scopes(operation) do
    {scope, _} = Map.fetch!(@operations, operation)
    ["finance:read", scope]
  end

  def granted?(%Actor{api_client_id: id, role: :member, scopes: scopes}, operation)
      when is_binary(id) and is_list(scopes) and
             (operation in [:invoice_deposit, :invoice_approve] or
                is_map_key(@operations, operation)) do
    Enum.all?(required_scopes(operation), &(&1 in scopes))
  end

  def granted?(_, _), do: false

  def active?(%Actor{bookkeeping_operation: op} = actor, op), do: granted?(actor, op)
  def active?(_, _), do: false

  # Bind the operation only after locking and validating the reviewed records.
  # A standalone grant cannot authorize an Ash write.
  def bind_invoice_deposit(actor, txn, invoice) do
    ids = %{
      txn_id: txn.id,
      invoice_id: invoice.id,
      source_id: BankTransactionMutationService.invoice_payment_source_id(txn)
    }

    %{actor | bookkeeping_operation: {:invoice_deposit, ids}}
  end

  # The summary service binds a single resource after checking the client profile.
  # The original actor still cannot read raw records. TenantMatch and RLS apply.
  def permits?(
        %Actor{
          api_client_id: id,
          role: :member,
          scopes: scopes,
          bookkeeping_operation: {:summary_activity, selected}
        },
        %{resource: resource, action: %{name: :read}},
        "finance:read"
      )
      when is_binary(id) and is_list(scopes) and
             selected in [Invoice, Payment, BankTransaction, JournalEntry] do
    "finance:activity" in scopes and
      (resource == selected or (selected == JournalEntry and resource == JournalEntryLine))
  end

  def permits?(
        %Actor{bookkeeping_operation: {:invoice_approve, id}} = actor,
        %{resource: resource, action: %{name: name}, changeset: %Ash.Changeset{} = changeset},
        "finance:write"
      ) do
    granted?(actor, :invoice_approve) and approval_action?(resource, name, changeset, id)
  end

  def permits?(
        %Actor{bookkeeping_operation: {:invoice_deposit, ids}} = actor,
        %{resource: resource, action: %{name: name}, changeset: %Ash.Changeset{} = changeset},
        "finance:write"
      ) do
    granted?(actor, :invoice_deposit) and
      deposit_action?(resource, name, changeset, ids)
  end

  # Posting a reviewed journal also creates its immutable version. This
  # specific provenance write does not confer other finance permissions.
  def permits?(
        %Actor{bookkeeping_operation: :reviewed_journal} = actor,
        %{
          resource: CanonicalVersion,
          action: %{name: :create_occurrence},
          changeset: %Ash.Changeset{} = changeset
        },
        "finance:write"
      ) do
    ReviewAccess.allowed?(actor, :journal_entry) and
      Ash.Changeset.get_argument(changeset, :document_type) == "finance.manual_journal_entry"
  end

  # Every accepted command records immutable provenance. Only allow the
  # canonical document kinds produced by this operation, including payment
  # allocations that update an invoice balance.
  def permits?(
        %Actor{bookkeeping_operation: op} = actor,
        %{
          resource: CanonicalVersion,
          action: %{name: :create_occurrence},
          changeset: %Ash.Changeset{} = changeset
        },
        "finance:write"
      ) do
    type = Ash.Changeset.get_argument(changeset, :document_type)
    granted?(actor, op) and version?(op, type)
  end

  def permits?(
        %Actor{bookkeeping_operation: :payment_create} = actor,
        %{resource: DocumentEdge, action: %{name: name}, changeset: %Ash.Changeset{} = changeset},
        "finance:write"
      )
      when name in [:create, :update_metadata] do
    granted?(actor, :payment_create) and settlement_edge?(changeset)
  end

  def permits?(
        %Actor{bookkeeping_operation: op} = actor,
        %{resource: resource, action: %{name: name}},
        permission
      )
      when permission in ["finance:write", "ledger:write"] and is_map_key(@operations, op) do
    {_, actions} = Map.fetch!(@operations, op)
    granted?(actor, op) and {resource, name} in actions
  end

  def permits?(_, _, _), do: false

  defp approval_action?(Invoice, :approve, changeset, id),
    do: changeset.data.id == id and changeset.data.approval_status == :pending_approval

  defp approval_action?(CanonicalVersion, :create_occurrence, changeset, id),
    do:
      Ash.Changeset.get_argument(changeset, :document_type) == "finance.invoice" and
        Ash.Changeset.get_argument(changeset, :document_id) == id

  defp approval_action?(_, _, _, _), do: false

  defp deposit_action?(Payment, :ingest, changeset, ids) do
    Ash.Changeset.get_attribute(changeset, :source_system) == "bank_transaction" and
      Ash.Changeset.get_attribute(changeset, :invoice_id) == ids.invoice_id and
      Ash.Changeset.get_attribute(changeset, :payment_method) == "bank_deposit" and
      Ash.Changeset.get_attribute(changeset, :currency) == "USD" and
      Ash.Changeset.get_attribute(changeset, :source_id) == ids.source_id
  end

  defp deposit_action?(Invoice, :update_balance, changeset, ids) do
    changeset.data.id == ids.invoice_id and
      Ash.Changeset.get_attribute(changeset, :payment_status) == :paid and
      Decimal.eq?(
        Ash.Changeset.get_argument(changeset, :amount_paid),
        changeset.data.total_amount
      )
  end

  defp deposit_action?(CanonicalVersion, :create_occurrence, changeset, ids) do
    case Ash.Changeset.get_argument(changeset, :document_type) do
      "finance.invoice" ->
        Ash.Changeset.get_argument(changeset, :document_id) == ids.invoice_id

      "finance.payment" ->
        payload = Ash.Changeset.get_argument(changeset, :payload_map)
        payload["source_id"] == ids.source_id and payload["invoice_id"] == ids.invoice_id

      _ ->
        false
    end
  end

  defp deposit_action?(DocumentEdge, name, changeset, ids)
       when name in [:create, :update_metadata] do
    (settlement_edge?(changeset) and
       Ash.Changeset.get_attribute(changeset, :target_document_id) == ids.invoice_id) or
      (name == :create and deposit_edge?(changeset, ids.txn_id))
  end

  defp deposit_action?(_, _, _, _), do: false

  defp deposit_edge?(changeset, txn_id) do
    Ash.Changeset.get_attribute(changeset, :source_document_type) == "bank_transaction" and
      Ash.Changeset.get_attribute(changeset, :source_document_id) == txn_id and
      Ash.Changeset.get_attribute(changeset, :target_document_type) == "payment" and
      Ash.Changeset.get_attribute(changeset, :edge_type) == :matches and
      Ash.Changeset.get_attribute(changeset, :source_system) == "bank_transaction_mutation"
  end

  defp settlement_edge?(changeset) do
    Ash.Changeset.get_attribute(changeset, :source_document_type) == "payment" and
      Ash.Changeset.get_attribute(changeset, :target_document_type) == "invoice" and
      Ash.Changeset.get_attribute(changeset, :edge_type) == :settles and
      Ash.Changeset.get_attribute(changeset, :source_system) == "payment_application"
  end

  defp version?(op, "finance.invoice"),
    do: op in [:invoice_create, :invoice_submit, :invoice_post, :payment_create]

  defp version?(:payment_create, "finance.payment"), do: true
  defp version?(:journal_create, "finance.manual_journal_entry"), do: true
  defp version?(_, _), do: false

  def attach?(actor, %Invoice{approval_status: :draft}, :create), do: active?(actor, :invoice_pdf)
  def attach?(_, _, _), do: false
end
