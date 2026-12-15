# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals do
  @moduledoc """
  Shared review boundary for finance writers. Payment preparation leaves the books
  untouched. Journal reviews point at a real, unposted entry.

  Manual submissions are scoped to a user and tenant. Chat owns conversation
  access and turn recovery. Both paths save the review and its Inbox task
  together, and only a current human member can approve the reviewed revision.
  """

  import Ecto.Query
  alias Backfill.{Accounts, Actor, Permissions, Repo, Tenants}
  alias Backfill.Domains.{Finance, Import, Inbox, Ledger}
  alias Backfill.FinancialProposals.{Journal, Payment}
  alias Backfill.Resources.Finance.Proposal

  @doc "Stage a payment for review. Retries must supply the same key and payload."
  def submit(actor, :record_payment, input, options) when is_map(input) and is_list(options) do
    with {:ok, actor} <- refresh_actor(actor),
         :ok <- can_write(actor, :manual),
         key when is_binary(key) and byte_size(key) > 0 <- options[:idempotency_key] do
      command_key = "manual:payment:" <> digest({actor.user.id, key})
      transaction(actor, fn -> submit_once(actor, input, command_key) end)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :idempotency_key_required}
    end
  end

  def submit(_, _, _, _), do: {:error, :invalid_proposal}

  defp submit_once(actor, input, key) do
    tenant_id = actor.tenant.id
    :ok = Repo.advisory_xact_lock(tenant_id, key)
    input_digest = digest(input)

    case Repo.one(from(p in Proposal, where: p.tenant_id == ^tenant_id and p.command_key == ^key)) do
      nil ->
        stage_review(actor, :payment, input, %{origin: :manual, command_key: key})

      %Proposal{digest: ^input_digest} = existing ->
        {:ok, existing}

      _ ->
        {:error, :idempotency_conflict}
    end
  end

  @doc "Stage a review inside the submitting adapter's authorized, idempotent transaction."
  def stage_review(actor, kind, input, source) when kind in [:payment, :journal_entry] do
    with :ok <- can_write(actor, source.origin),
         {:ok, payload, result} <- prepare(kind, actor, input, source.command_key),
         {:ok, proposal} <-
           Finance.create_proposal(
             Map.merge(source, %{
               tenant_id: actor.tenant.id,
               proposed_by_id: actor.user.id,
               kind: kind,
               status: :draft,
               payload: payload,
               digest: digest(payload),
               result: result
             }),
             opts(actor)
           ),
         {:ok, task} <- Inbox.create_task(task_attrs(proposal), opts(actor)) do
      Finance.update_proposal(
        proposal,
        %{result: Map.put(result, "task_id", task.id)},
        opts(actor)
      )
    end
  end

  defp prepare(:payment, actor, input, _key), do: Payment.prepare(actor, input)
  defp prepare(:journal_entry, actor, input, key), do: Journal.prepare(actor, input, key)

  defp task_attrs(proposal) do
    Map.merge(task_source(proposal), %{
      tenant_id: proposal.tenant_id,
      metadata: %{"proposal_id" => proposal.id}
    })
  end

  defp task_source(%{kind: :journal_entry} = proposal) do
    %{
      task_type: :journal_entry_review,
      source_type: "journal_entry",
      source_id: proposal.result["document_id"],
      title: proposal.payload["memo"] || "Review journal entry"
    }
  end

  defp task_source(%{kind: :payment} = proposal) do
    %{
      task_type: :payment_review,
      source_type: "financial_proposal",
      source_id: proposal.id,
      title: "Review payment: #{proposal.result["customer_name"]}",
      description:
        "#{proposal.payload["currency"]} #{proposal.payload["amount"]} on #{proposal.payload["payment_date"]}"
    }
  end

  @doc "Read a shared review under the caller’s tenant and finance permissions."
  def get(%Actor{user: %{id: _}} = actor, id), do: Finance.get_proposal(id, opts(actor))
  def get(_, _), do: {:error, :forbidden}

  @doc "Approve the exact saved draft, or return its existing result on a retry."
  def approve(actor, id, expected_digest) do
    with_review(actor, id, expected_digest, &finish_approval/3)
  end

  def revise_journal(actor, id, expected_digest, payload) do
    with_review(actor, id, expected_digest, fn
      %Proposal{kind: :journal_entry, status: :draft} = proposal, actor, _task ->
        Journal.revise(actor, proposal, payload)

      _, _, _ ->
        {:error, :stale_proposal}
    end)
  end

  defp with_review(actor, id, expected_digest, action) do
    with {:ok, actor} <- refresh_actor(actor) do
      transaction(actor, fn -> review_locked(actor, id, expected_digest, action) end)
    end
  end

  defp review_locked(actor, id, expected_digest, action) do
    with {:ok, proposal} <- lock_proposal(actor, id),
         :ok <- can_write(actor, proposal.origin),
         true <- proposal.digest == expected_digest and proposal.status in [:draft, :complete],
         true <- digest(proposal.payload) == proposal.digest,
         {:ok, task} <- review_task(actor, proposal),
         true <- proposal.status == :complete or task.status in [:open, :in_progress] do
      action.(proposal, actor, task)
    else
      false -> {:error, :stale_proposal}
      error -> error
    end
  end

  # Other assistant receipts can refer to an existing document review. Only
  # payment and journal proposals own a task and may change its status.
  defp review_task(actor, %{kind: kind, result: %{"task_id" => id}} = proposal)
       when kind in [:payment, :journal_entry] and is_binary(id) do
    with {:ok, task} <- Inbox.get_task(id, opts(actor)),
         true <- paired?(proposal, task) do
      {:ok, task}
    else
      false -> {:error, :invalid_proposal}
      error -> error
    end
  end

  defp review_task(_, _), do: {:error, :invalid_proposal}

  defp paired?(proposal, task) do
    task.id == proposal.result["task_id"] and task.metadata["proposal_id"] == proposal.id and
      case {proposal.kind, task.task_type} do
        {:payment, :payment_review} ->
          task.source_id == proposal.id

        {:journal_entry, :journal_entry_review} ->
          task.source_id == proposal.result["document_id"]

        _ ->
          false
      end
  end

  defp lock_proposal(actor, id) do
    Finance.get_proposal(id, Keyword.put(opts(actor), :query, lock: :for_update))
  end

  defp finish_approval(%{status: :complete} = proposal, _actor, _task), do: {:ok, proposal}

  defp finish_approval(proposal, actor, task) do
    with {:ok, result} <- commit(proposal, actor),
         {:ok, saved} <-
           Finance.update_proposal(
             proposal,
             %{
               status: :complete,
               approved_by_id: actor.user.id,
               result: Map.merge(proposal.result, result)
             },
             opts(actor)
           ),
         {:ok, _} <- Inbox.resolve_task(task, %{resolved_by_id: actor.user.id}, opts(actor)) do
      {:ok, saved}
    end
  end

  defp commit(%{kind: :payment} = proposal, actor), do: Payment.commit(proposal, actor)
  defp commit(%{kind: :journal_entry} = proposal, actor), do: Journal.commit(proposal, actor)

  @doc "Dismiss through the same Inbox action used for single and bulk review."
  def dismiss(actor, id) do
    with {:ok, actor} <- refresh_actor(actor),
         :ok <- can_write(actor, :manual),
         {:ok, proposal} <- Finance.get_proposal(id, opts(actor)),
         {:ok, task} <- review_task(actor, proposal),
         {:ok, _} <- Inbox.dismiss_task(task, %{resolved_by_id: actor.user.id}, opts(actor)) do
      Finance.get_proposal(id, opts(actor))
    end
  end

  @doc "Mirror dismissal or reopening inside the corresponding Inbox action transaction."
  # Locking the proposal first orders dismissal and reopening against approval.
  def transition_task(actor, task, status) when status in [:dismissed, :draft] do
    with {:ok, actor} <- refresh_actor(actor),
         :ok <- can_write(actor, :manual),
         true <- actor.tenant.id == task.tenant_id,
         {:ok, proposal} <- lock_proposal(actor, task.metadata["proposal_id"]),
         true <- paired?(proposal, task),
         true <- proposal.status in [:draft, :dismissed] do
      Finance.update_proposal(proposal, %{status: status}, opts(actor))
    else
      false -> {:error, :stale_proposal}
      error -> error
    end
  end

  @doc "Reads only the exact source file explicitly shared as evidence on an authorized proposal."
  def evidence_upload(actor, proposal_id, upload_id) do
    with {:ok, actor} <- refresh_actor(actor),
         {:ok, proposal} <- get(actor, proposal_id),
         attachment when is_map(attachment) <-
           Enum.find(proposal.evidence["attachments"] || [], &(&1["id"] == upload_id)),
         {:ok, upload} <-
           Import.get_upload(upload_id, tenant: actor.tenant.id, authorize?: false),
         true <- upload.status != :deleted and upload.sha256 == attachment["sha256"] do
      {:ok, upload}
    else
      _ -> {:error, :unavailable}
    end
  end

  @doc "Reload active human membership before financial actions and evidence access."
  def refresh_actor(%Actor{user: %{id: user_id}, tenant: %{id: tenant_id}} = previous) do
    with user when not is_nil(user) <- Accounts.get_user(user_id),
         nil <- user.deactivated_at,
         {:ok, membership} <- Accounts.get_tenant_user_for_user_and_tenant(user_id, tenant_id),
         true <- membership.invite_status == :accepted,
         {:ok, tenant} <- Tenants.get_tenant(tenant_id) do
      actor = %{Actor.new(user, tenant, membership) | impersonator: previous.impersonator}

      if Permissions.has_permission?(actor, "finance:read"),
        do: {:ok, actor},
        else: {:error, :forbidden}
    else
      _ -> {:error, :forbidden}
    end
  end

  def refresh_actor(_), do: {:error, :forbidden}

  @doc "Check finance write access and honor the assistant write switch for chat proposals."
  def can_write(%Actor{user: %{id: _}} = actor, origin) do
    cond do
      origin == :assistant and System.get_env("BACKFILL_ASSISTANT_WRITES_DISABLED") == "true" ->
        {:error, :writes_disabled}

      Permissions.has_permission?(actor, "finance:write") ->
        :ok

      true ->
        {:error, :forbidden}
    end
  end

  def can_write(_, _), do: {:error, :forbidden}

  @doc "Scope finance domain calls to the signed-in actor."
  def opts(actor), do: [actor: actor, tenant: Actor.tenant_id(actor)]

  def digest(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode16(case: :lower)

  def accounts_valid(actor, lines) when is_list(lines) do
    Enum.reduce_while(lines, :ok, fn line, :ok ->
      case Ledger.get_canonical_account(line["account_id"], opts(actor)) do
        {:ok, %{active: true}} -> {:cont, :ok}
        _ -> {:halt, {:error, "Choose active accounts from this company's chart of accounts."}}
      end
    end)
  end

  def accounts_valid(_, _), do: {:error, "Journal lines are required."}

  def workflow_opts(actor, action, key, target \\ nil, executor \\ __MODULE__) do
    provenance = [
      surface: :ui,
      action: action,
      idempotency_key: key,
      executor_id: to_string(executor)
    ]

    provenance =
      if target, do: Keyword.put(provenance, :target_document_id, target), else: provenance

    opts(actor) ++
      [
        actor_provenance: provenance,
        quarantine?: false,
        reactor_async?: false,
        workflow_tracking?: false
      ]
  end

  @doc "Save proposal and task changes atomically, then refresh the Inbox and any linked chat."
  def transaction(actor, fun) do
    result =
      Repo.transaction(fn ->
        case Repo.with_tenant(actor.tenant.id, fun) do
          {:ok, value} -> value
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, %Proposal{} = proposal} -> notify(actor, proposal)
      {:ok, _} -> notify_inbox(actor)
      _ -> :ok
    end

    result
  end

  def topic(actor, id), do: "assistant_proposals:#{actor.tenant.id}:#{id}"

  @doc "Notify reviewers when a proposal changes after a successful transaction."
  def notify(actor, proposal) do
    notify_inbox(actor)

    if proposal.conversation_id do
      Phoenix.PubSub.broadcast(
        Backfill.PubSub,
        topic(actor, proposal.conversation_id),
        {:assistant_proposal_changed, proposal.conversation_id, proposal.id}
      )
    end
  end

  defp notify_inbox(actor) do
    Phoenix.PubSub.broadcast(Backfill.PubSub, "inbox:#{actor.tenant.id}", {:inbox_updated, nil})
  end

  def error_message(:forbidden), do: "Your current access does not allow this action."

  def error_message(:stale_proposal),
    do: "This draft changed. Reload it and review the latest version."

  def error_message(:duplicate_payment),
    do: "A matching payment exists. Review existing payments before recording another."

  def error_message(:invalid_proposal), do: "This action has no financial review available."

  def error_message(:invalid_payment),
    do: "Check the invoice balance, payment amount, currency, date, and receiving account."

  def error_message(:writes_disabled),
    do: "Assistant accounting actions are temporarily disabled. Existing drafts remain available."

  def error_message(error) when is_binary(error), do: error

  def error_message(_),
    do: "The request could not be completed. Review the details and try again."
end
