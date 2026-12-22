# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.BookkeepingAccess do
  @moduledoc """
  A restricted API key can perform one validated operation per request.
  No operator scope implies finance or ledger write permission. The API
  activates the operation only on designated routes, before replay. Ash
  still checks tenant ownership and restricts the underlying resource actions.
  """

  alias Backfill.Actor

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

  def granted?(%Actor{api_client_id: id, role: :member, scopes: scopes}, operation)
      when is_binary(id) and is_list(scopes) and is_map_key(@operations, operation) do
    {scope, _} = Map.fetch!(@operations, operation)
    "finance:read" in scopes and scope in scopes
  end

  def granted?(_, _), do: false

  def active?(%Actor{bookkeeping_operation: op} = actor, op), do: granted?(actor, op)
  def active?(_, _), do: false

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
    granted?(actor, :payment_create) and
      Ash.Changeset.get_attribute(changeset, :source_document_type) == "payment" and
      Ash.Changeset.get_attribute(changeset, :target_document_type) == "invoice" and
      Ash.Changeset.get_attribute(changeset, :edge_type) == :settles and
      Ash.Changeset.get_attribute(changeset, :source_system) == "payment_application"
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

  defp version?(op, "finance.invoice"),
    do: op in [:invoice_create, :invoice_submit, :invoice_post, :payment_create]

  defp version?(:payment_create, "finance.payment"), do: true
  defp version?(:journal_create, "finance.manual_journal_entry"), do: true
  defp version?(_, _), do: false

  def attach?(actor, %Invoice{approval_status: :draft}, :create), do: active?(actor, :invoice_pdf)
  def attach?(_, _, _), do: false
end
