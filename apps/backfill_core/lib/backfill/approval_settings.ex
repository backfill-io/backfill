# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.ApprovalSettings do
  @moduledoc """
  Resolves per-document-type approval settings for a tenant.

  Checks `tenant.approval_settings` map for per-type overrides,
  then falls back to `tenant.posting_mode`.
  """

  # Canonical settings keys — the approval_settings map on Tenant uses these.
  # Document types may arrive with or without a "finance." prefix (resource
  # approve actions use "finance.invoice", ingest reactors use "invoice").
  # normalize_key/1 strips the prefix before lookup.
  @type_key_map %{
    "invoice" => "invoice",
    "expense" => "expense",
    "vendor_bill" => "vendor_bill",
    "sales_receipt" => "sales_receipt",
    "credit_memo" => "credit_memo",
    "purchase_order" => "purchase_order"
  }

  @doc """
  Check if a document type requires approval for this tenant.
  """
  def requires_approval?(tenant, document_type) do
    posting_mode_for(tenant, document_type) == :require_approval
  end

  @doc """
  Whether the source document must wait before running its posting policy.

  On customer receipts, status describes payment completion. Only an explicit
  approval_status can hold the source document for review. The posting mode
  still determines whether the resulting journal is a draft.
  """
  def unapproved_document?("fx_revaluation", _, _), do: false
  def unapproved_document?(_, _, false), do: false

  def unapproved_document?(type, payload, true) do
    approval = payload[:approval_status] || payload["approval_status"]

    status =
      if type in ["payment", "finance.payment"],
        do: approval,
        else: approval || payload[:status] || payload["status"]

    status not in [nil, "approved", :approved]
  end

  @doc "Choose the workflow action for a user submitting a draft."
  def submit_action(tenant, document_type) do
    if requires_approval?(tenant, document_type), do: :submit, else: :post
  end

  @doc """
  Returns the posting mode for a document type.

  Resolution order:
  1. Per-type setting in `approval_settings` map (if key exists)
  2. Fall back to `tenant.posting_mode`
  3. Default `:auto_post`
  """
  def posting_mode_for(tenant, document_type) do
    settings = tenant.approval_settings || %{}
    key = Map.get(@type_key_map, normalize_key(document_type))

    cond do
      key && Map.has_key?(settings, key) ->
        if settings[key], do: :require_approval, else: :auto_post

      tenant.posting_mode in [:auto_post, :require_approval] ->
        tenant.posting_mode

      true ->
        :auto_post
    end
  end

  defp normalize_key("finance." <> rest), do: rest
  defp normalize_key(key), do: key
end
