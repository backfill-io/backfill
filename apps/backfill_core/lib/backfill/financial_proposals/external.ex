# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.External do
  @moduledoc """
  Stages one externally prepared review with private evidence. Only the submitting
  client's receipt leaves this boundary. The reviewer sees the enriched fields.
  """

  import Ecto.Query

  alias Backfill.Domains.{Finance, Inbox}
  alias Backfill.FinancialProposals

  alias Backfill.FinancialProposals.{
    Deposit,
    Evidence,
    InvoiceImport,
    InvoicePDF,
    Payment,
    Submitter
  }

  alias Backfill.Repo
  alias Backfill.Resources.Finance.Proposal

  @actions %{"import_invoice" => :invoice_import, "record_payment" => :payment}
  @statuses %{draft: "pending_review", complete: "applied", dismissed: "dismissed"}

  def submit(actor, params, key) do
    with :ok <- authorize(actor),
         :ok <- valid_key(key),
         {:ok, request} <- decode(params, actor, key),
         {:ok, proposal} <-
           FinancialProposals.transaction(actor, fn -> stage_once(actor, request) end) do
      {:ok, receipt(proposal)}
    end
  end

  def get(actor, id) do
    with :ok <- authorize(actor),
         {:ok, id} <- Ecto.UUID.cast(id),
         %Proposal{} = proposal <-
           Repo.with_tenant(actor.tenant.id, fn ->
             Repo.one(from(p in own(actor), where: p.id == ^id))
           end) do
      {:ok, receipt(proposal)}
    else
      {:error, :forbidden} = error -> error
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Prepare a private operator draft with the same duplicate checks as API intake.
  The person who stages it also reviews it, so the source file is optional. A
  supplied file is validated and bound exactly like API evidence.
  """
  def stage_operator(actor, params, key) do
    with :ok <- FinancialProposals.can_write(actor, :operator),
         {:ok, request} <- decode_operator(params, actor, key) do
      prepare(actor, %{request | key: key})
    end
  end

  defp authorize(actor) do
    if Submitter.authorized?(actor), do: :ok, else: {:error, :forbidden}
  end

  defp own(actor) do
    from(p in Proposal,
      where:
        p.tenant_id == ^actor.tenant.id and p.api_client_id == ^actor.api_client_id and
          p.origin == :api
    )
  end

  defp valid_key(key) when is_binary(key) and byte_size(key) in 1..255 do
    if String.trim(key) == "", do: {:error, :idempotency_key_required}, else: :ok
  end

  defp valid_key(_), do: {:error, :idempotency_key_required}

  defp decode_operator(params, actor, key) when is_map_key(params, "evidence"),
    do: decode(params, actor, key)

  defp decode_operator(%{"action" => action, "payload" => payload} = params, actor, key)
       when map_size(params) == 2 and is_map(payload) and is_map_key(@actions, action),
       do: {:ok, request(actor, key, action, nil, payload, nil)}

  defp decode_operator(_, _, _), do: {:error, :invalid_proposal}

  defp decode(
         %{"action" => action, "payload" => payload, "evidence" => evidence} = params,
         actor,
         key
       )
       when is_map(payload) and is_map_key(@actions, action) do
    kind = @actions[action]
    batch = params["batch_id"]

    with true <- Map.drop(params, ~w(action payload evidence batch_id)) == %{},
         true <- not Map.has_key?(params, "batch_id") or valid_batch?(batch),
         {:ok, file} <- Evidence.decode(kind, evidence) do
      {:ok, request(actor, key, action, batch, payload, file)}
    else
      false -> {:error, :invalid_proposal}
      error -> error
    end
  end

  defp decode(_, _, _), do: {:error, :invalid_proposal}

  defp request(actor, key, action, batch, payload, file) do
    source = if file, do: Map.delete(file, :bytes)

    %{
      kind: @actions[action],
      batch_id: batch,
      payload: payload,
      file: file,
      key: "api:" <> FinancialProposals.digest({actor.api_client_id, key}),
      digest: FinancialProposals.digest({action, batch, payload, source})
    }
  end

  defp valid_batch?(batch) do
    is_binary(batch) and String.length(batch) in 1..120 and String.trim(batch) != "" and
      not String.match?(batch, ~r/[[:cntrl:]]/)
  end

  defp stage_once(actor, request) do
    :ok = Repo.advisory_xact_lock(actor.tenant.id, request.key)

    case Repo.one(from(p in own(actor), where: p.command_key == ^request.key)) do
      nil -> prepare(actor, request)
      %Proposal{evidence: %{"input_digest" => hash}} = p when hash == request.digest -> {:ok, p}
      _ -> {:error, :idempotency_conflict}
    end
  end

  defp prepare(actor, request) do
    with {:ok, payload, result} <- build(actor, request.kind, request.payload),
         identity = identity(request.kind, payload, result),
         :ok <-
           available(
             actor.tenant.id,
             %{request | payload: payload},
             identity,
             request.file && request.file.sha256
           ) do
      ref = request.file && Evidence.reference(request.file)

      attrs = %{
        tenant_id: actor.tenant.id,
        kind: request.kind,
        command_key: request.key,
        batch_id: request.batch_id,
        payload: payload,
        result: Map.put(result, "task_id", Ecto.UUID.generate()),
        digest: FinancialProposals.digest(payload),
        evidence: %{
          "input_digest" => request.digest,
          "identity" => identity,
          "attachments" => List.wrap(ref)
        }
      }

      save(actor, attrs, ref, request.file)
    end
  end

  defp save(%{user: %{id: id}} = actor, attrs, ref, file) do
    attrs =
      attrs
      |> Map.delete(:batch_id)
      |> Map.update!(:result, &Map.delete(&1, "task_id"))
      |> Map.merge(%{origin: :operator, proposed_by_id: id})

    with {:ok, proposal} <- Finance.create_proposal(attrs, FinancialProposals.opts(actor)),
         :ok <- if(file, do: Evidence.store(actor, ref, file), else: :ok) do
      {:ok, proposal}
    end
  end

  defp save(actor, attrs, ref, file) do
    opts = FinancialProposals.opts(actor)

    with {:ok, proposal} <- Finance.submit_external_proposal(attrs, opts),
         {:ok, _} <- Inbox.stage_proposal_task(task_attrs(proposal), opts),
         :ok <- Evidence.store(actor, ref, file) do
      {:ok, proposal}
    end
  end

  defp build(actor, :invoice_import, input), do: InvoiceImport.prepare(actor, input)
  defp build(actor, :payment, input), do: Deposit.prepare(actor, input)

  # Different exports, cropped screenshots and credential rotations can all
  # produce different request IDs for the same business event.
  defp identity(:invoice_import, payload, _result) do
    FinancialProposals.digest({:invoice, String.downcase(payload["document_number"])})
  end

  defp identity(:payment, payload, result), do: Payment.identity(result["customer_id"], payload)

  def check_reopen(%{origin: :api} = proposal, :draft) do
    [ref] = proposal.evidence["attachments"]

    available(
      proposal.tenant_id,
      proposal,
      proposal.evidence["identity"],
      ref["sha256"],
      proposal.id
    )
  end

  def check_reopen(_, _), do: :ok

  defp available(tenant_id, %{kind: kind} = request, identity, file_hash, ignored_id \\ nil) do
    :ok = Repo.advisory_xact_lock(tenant_id, identity)
    same_identity = dynamic([p], fragment("?->>'identity' = ?", p.evidence, ^identity))
    match = same_event(tenant_id, request, same_identity, file_hash)

    query =
      from(p in Proposal,
        where:
          p.tenant_id == ^tenant_id and p.origin in [:api, :operator] and p.kind == ^kind and
            p.status in [:draft, :complete],
        where: ^match,
        select: {p.origin, p.status, p.proposed_by_id}
      )

    query = if ignored_id, do: from(p in query, where: p.id != ^ignored_id), else: query

    if query |> Repo.all() |> Enum.any?(&reserved?(tenant_id, kind, &1)) do
      if kind == :invoice_import,
        do: {:error, :duplicate_invoice},
        else: {:error, :duplicate_payment}
    else
      :ok
    end
  end

  defp same_event(_, %{kind: :invoice_import}, same_identity, nil), do: same_identity

  # A single PDF represents one issued invoice even if extraction misreads the number.
  defp same_event(tenant_id, %{kind: :invoice_import}, same_identity, file_hash) do
    InvoicePDF.lock!(tenant_id, file_hash)
    pdf = InvoicePDF.matches(file_hash)
    dynamic([p], ^same_identity or ^pdf)
  end

  # One screenshot can contain several deposits. Keep the original stored
  # identity so older drafts still participate and compare the account separately.
  defp same_event(_, %{kind: :payment, payload: payload}, same_identity, _) do
    account = payload["deposit_account_id"]
    dynamic([p], ^same_identity and fragment("?->>'deposit_account_id' = ?", p.payload, ^account))
  end

  # Nobody else can see or dismiss a private operator draft. Once its owner
  # loses access it must not block the same document from being submitted again.
  # The import and payment commands repeat their duplicate checks at approval.
  defp reserved?(tenant_id, kind, {:operator, :draft, owner_id}),
    do: FinancialProposals.reviewer?(tenant_id, owner_id, kind)

  defp reserved?(_, _, _), do: true

  defp task_attrs(proposal) do
    metadata = %{
      "origin" => "api",
      "action" => action(proposal.kind),
      "proposal_id" => proposal.id,
      "batch_id" => proposal.batch_id,
      "digest" => proposal.digest
    }

    proposal
    |> FinancialProposals.task_source()
    |> Map.take([:task_type, :source_id, :title, :description])
    |> Map.merge(%{
      tenant_id: proposal.tenant_id,
      id: proposal.result["task_id"],
      metadata: metadata
    })
  end

  def action(:invoice_import), do: "import_invoice"
  def action(:payment), do: "record_payment"

  defp receipt(proposal) do
    %{
      "id" => proposal.id,
      "object" => "proposal",
      "action" => action(proposal.kind),
      "status" => Map.fetch!(@statuses, proposal.status),
      "batch_id" => proposal.batch_id,
      "inbox_task_id" => proposal.result["task_id"],
      "document_id" => proposal.result["document_id"]
    }
  end
end
