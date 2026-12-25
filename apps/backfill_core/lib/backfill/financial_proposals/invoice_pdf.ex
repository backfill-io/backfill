# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.InvoicePDF do
  @moduledoc false

  import Ecto.Query

  alias Backfill.Repo
  alias Backfill.Resources.Finance.Proposal

  def hash(%{evidence: %{"attachments" => [%{"sha256" => hash}]}}), do: hash
  def hash(_), do: nil

  def lock!(tenant_id, hash) do
    :ok = Repo.advisory_xact_lock(tenant_id, "invoice-pdf:" <> hash)
  end

  def matches(hash) do
    dynamic([p], fragment("? #>> '{attachments,0,sha256}' = ?", p.evidence, ^hash))
  end

  # A restored reviewer may have a competing draft. The first completed import
  # wins, even when the two drafts extracted different invoice numbers.
  def check(proposal, mode) when mode in [:preview, :commit] do
    check(proposal.tenant_id, hash(proposal), mode)
  end

  defp check(_, nil, _), do: :ok

  defp check(tenant_id, hash, mode) do
    # Serialize with staging and competing approvals before reading completions.
    if mode == :commit, do: lock!(tenant_id, hash)
    pdf = matches(hash)

    completed =
      from(p in Proposal,
        where: p.tenant_id == ^tenant_id and p.kind == :invoice_import,
        where: p.origin in [:api, :operator] and p.status == :complete,
        where: ^pdf
      )

    if Repo.exists?(completed), do: {:error, :duplicate_invoice}, else: :ok
  end
end
