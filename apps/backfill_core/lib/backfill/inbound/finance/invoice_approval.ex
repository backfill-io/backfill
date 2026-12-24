# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.InvoiceApproval do
  @moduledoc """
  Bind one direct approval to a reviewed invoice, its version, evidence and
  company policy. Only the final transition gets a restricted Ash grant.
  """

  import Ecto.Query, only: [from: 2]
  require Ash.Query

  alias Backfill.ApiClients.ApiClient
  alias Backfill.ApprovalSettings
  alias Backfill.Domains.Document
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Repo
  alias Backfill.Resources.{Attachment, Tenant}
  alias Backfill.Resources.Finance.{Customer, Invoice}
  alias Backfill.Tenants

  def review(actor, id) do
    tenant = actor.tenant
    opts = [actor: actor, tenant: tenant.id]
    query = Invoice |> Ash.Query.filter(id == ^id) |> Ash.Query.load([:customer, :document_lines])

    with {:ok, %Invoice{} = invoice} <- Ash.read_one(query, opts),
         {:ok, version} <-
           Document.get_latest_document_version(invoice.id, [not_found_error?: false] ++ opts) do
      files = Repo.with_tenant(tenant.id, fn -> attachments(tenant.id, invoice.id) end)
      payload = (version && version.payload) || %{}

      revision = %{
        invoice: fields(invoice),
        customer: invoice.customer && Map.take(invoice.customer, [:id, :name, :updated_at]),
        version: version && version.id,
        payload: payload,
        lines: invoice.document_lines |> Enum.sort_by(& &1.id) |> Enum.map(&fields/1),
        attachments: files,
        policy: ApprovalSettings.posting_mode_for(tenant, "invoice"),
        settings:
          Map.take(tenant, [
            :functional_currency,
            :books_closed_through,
            :closing_date_enforcement
          ])
      }

      {:ok, %{invoice: invoice, payload: payload, revision: digest(revision)}}
    end
  end

  defp fields(%resource{} = record), do: Map.take(record, resource.__schema__(:fields))

  defp digest(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode16(case: :lower)

  # These immutable descriptors include the tenant-scoped storage identity.
  # Only their digest leaves this service.
  defp attachments(tenant_id, id) do
    Repo.all(
      from(a in Attachment,
        where: a.tenant_id == ^tenant_id and a.record_type == "invoice" and a.record_id == ^id,
        order_by: a.id
      )
    )
    |> Enum.map(&fields/1)
  end

  def approve(actor, id, expected, provenance) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        transition = fn -> approve_locked(actor, id, expected, provenance) end

        Repo.transact(fn ->
          # Deferred canonical link checks run after the nested tenant scope exits.
          Repo.put_tenant(actor.tenant.id)
          Repo.with_tenant(actor.tenant.id, transition)
        end)

      :error ->
        {:error, :missing_invoice}
    end
  end

  defp approve_locked(actor, id, expected, provenance) do
    tenant_id = actor.tenant.id
    Repo.one!(from(t in Tenant, where: t.id == ^tenant_id, select: t.id, lock: "FOR SHARE"))
    tenant = Tenants.get_tenant!(tenant_id)
    actor = %{actor | tenant: tenant}

    with :ok <- lock_invoice(tenant_id, id),
         :ok <- current_key(actor),
         {:ok,
          %{revision: ^expected, invoice: %Invoice{approval_status: :pending_approval} = invoice}} <-
           review(actor, id),
         :open <- PeriodLock.status(tenant, invoice.effective_date || invoice.document_date) do
      InvoiceWorkflow.perform_action(tenant, invoice, :approve,
        actor: bind(actor, id),
        actor_provenance: provenance,
        reactor_async?: false,
        workflow_tracking?: false,
        quarantine?: false
      )
    else
      {:error, _} = error -> error
      {:ok, nil} -> {:error, :missing_invoice}
      _ -> {:error, :stale_review}
    end
  end

  defp lock_invoice(tenant_id, id) do
    invoice =
      Repo.one(
        from(i in Invoice,
          where: i.tenant_id == ^tenant_id and i.id == ^id,
          select: %{customer_id: i.customer_id},
          lock: "FOR UPDATE"
        )
      )

    if invoice do
      Repo.document_version_xact_lock(tenant_id, id)

      if invoice.customer_id do
        Repo.one(
          from(c in Customer,
            where: c.tenant_id == ^tenant_id and c.id == ^invoice.customer_id,
            select: c.id,
            lock: "FOR SHARE"
          )
        )
      end

      :ok
    else
      {:error, :missing_invoice}
    end
  end

  defp current_key(actor) do
    now = DateTime.utc_now()

    query =
      from(c in ApiClient,
        where: c.tenant_id == ^actor.tenant.id and c.id == ^actor.api_client_id,
        where: is_nil(c.revoked_at) and (is_nil(c.expires_at) or c.expires_at > ^now),
        select: {c.profile, c.scopes},
        lock: "FOR SHARE"
      )

    case Repo.one(query) do
      {profile, scopes}
      when scopes == actor.scopes and
             (actor.bookkeeping_operation != :invoice_approve or profile == "operator") ->
        :ok

      _ ->
        {:error, :approval_forbidden}
    end
  end

  defp bind(%{bookkeeping_operation: :invoice_approve} = actor, id),
    do: %{actor | bookkeeping_operation: {:invoice_approve, id}}

  defp bind(actor, _id), do: actor
end
