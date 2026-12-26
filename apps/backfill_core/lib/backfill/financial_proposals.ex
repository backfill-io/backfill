# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals do
  @moduledoc """
  Shared review boundary for finance writers. Payment preparation leaves the books
  untouched. Journal reviews point at a real, unposted entry.

  Manual submissions are scoped to a user and tenant. Chat owns conversation
  access and turn recovery. API clients can submit evidence-backed drafts.
  All paths save the review and its Inbox task
  together, and only a current human member can approve the reviewed revision.
  """

  import Ecto.Query
  alias Backfill.{Accounts, Actor, Permissions, Repo, Tenants}
  alias Backfill.Domains.{Finance, Import, Inbox, Ledger}

  alias Backfill.FinancialProposals.{
    Batch,
    Deposit,
    Evidence,
    External,
    InvoiceImport,
    Journal,
    Payment,
    ReviewAccess
  }

  alias Backfill.FinancialProposals.Workspace.Store
  alias Backfill.Resources.Finance.Proposal
  alias Backfill.Resources.Tenant

  defdelegate submit_external(actor, params, key), to: External, as: :submit
  defdelegate get_external(actor, id), to: External, as: :get
  defdelegate preview_selected(actor, task_ids), to: Batch
  defdelegate approve_selected(actor, pairs), to: Batch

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

  @doc "Describe the Inbox task for a saved financial review."
  def task_source(%{kind: :invoice_import} = proposal) do
    %{
      task_type: :invoice_import_review,
      source_type: "financial_proposal",
      source_id: proposal.id,
      title:
        "Import invoice #{proposal.result["invoice_number"]} · #{proposal.result["customer_name"]}",
      description:
        "#{proposal.payload["currency"]} #{proposal.payload["total_amount"]} on #{proposal.payload["document_date"]}"
    }
  end

  def task_source(%{kind: :journal_entry} = proposal) do
    %{
      task_type: :journal_entry_review,
      source_type: "journal_entry",
      source_id: proposal.result["document_id"],
      title: proposal.payload["memo"] || "Review journal entry"
    }
  end

  def task_source(%{kind: :payment} = proposal) do
    %{
      task_type: :payment_review,
      source_type: "financial_proposal",
      source_id: proposal.id,
      title: "Review payment: #{proposal.result["customer_name"]}",
      description:
        "#{proposal.payload["currency"]} #{proposal.payload["amount"]} on #{proposal.payload["payment_date"]}"
    }
  end

  @doc "Read a shared review or a private operator item owned by the current reviewer."
  def get(%Actor{user: %{id: user_id}} = actor, id) when is_binary(user_id) do
    case find(actor, id) do
      {:ok, %Proposal{origin: :operator} = proposal} = result ->
        with true <- proposal.proposed_by_id == user_id,
             {:ok, current} <- refresh_actor(actor),
             true <- ReviewAccess.allowed?(current, proposal.kind) do
          result
        else
          _ -> {:error, :not_found}
        end

      other ->
        other
    end
  end

  def get(_, _), do: {:error, :forbidden}

  @doc "Check the Inbox route. Approval, dismissal and reopening check again under lock."
  def batch_review_required?(actor, proposals) do
    submitted = for %{origin: :api, id: id} <- proposals, do: id

    Enum.any?(proposals, &(&1.origin == :operator)) or
      (submitted != [] and
         Repo.with_tenant(actor.tenant.id, fn -> Store.claimed?(actor, submitted) end))
  end

  @doc "Approve the exact saved draft, or return its existing result on a retry."
  def approve(actor, id, expected_digest) do
    with_review(actor, id, expected_digest, &finish_approval/3)
  end

  @doc "Apply the next API item inside the owning batch's locked execution transaction."
  def approve_workspace_item(actor, id, expected_digest) do
    if Repo.in_transaction?(),
      do: review_locked(actor, id, expected_digest, &finish_approval/3, :workspace),
      else: {:error, :stale_proposal}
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
      transaction(actor, fn -> review_locked(actor, id, expected_digest, action, :inbox) end)
    end
  end

  defp review_locked(actor, id, expected_digest, action, source) do
    with {:ok, proposal} <- lock_proposal(actor, id),
         :ok <- can_write(actor, proposal.origin),
         :ok <- review_access(actor, proposal),
         true <- proposal.digest == expected_digest and proposal.status in [:draft, :complete],
         true <- digest(proposal.payload) == proposal.digest,
         :ok <- review_path(actor, proposal, source),
         {:ok, task} <- review_task(actor, proposal),
         true <- proposal.status == :complete or task.status in [:open, :in_progress] do
      action.(proposal, actor, task)
    else
      false -> {:error, :stale_proposal}
      error -> error
    end
  end

  defp review_access(actor, proposal) do
    if ReviewAccess.allowed?(actor, proposal.kind), do: :ok, else: {:error, :forbidden}
  end

  # Existing Inbox retries may read the completed result. A draft claimed by
  # a current reviewer can change only through the owning batch, even for its owner.
  defp review_path(_, %{status: :complete}, :inbox), do: :ok

  defp review_path(actor, proposal, :workspace) do
    if proposal.origin == :api and Store.executing_item?(actor, proposal.id),
      do: :ok,
      else: {:error, :stale_proposal}
  end

  defp review_path(actor, proposal, :inbox) do
    if batch_review_required?(actor, [proposal]), do: {:error, :workspace_required}, else: :ok
  end

  # Other assistant receipts can refer to an existing document review.
  defp review_task(actor, %{kind: kind, result: %{"task_id" => id}} = proposal)
       when kind in [:payment, :journal_entry, :invoice_import] and is_binary(id) do
    with {:ok, task} <- Inbox.get_task(id, opts(actor)),
         true <- paired?(proposal, task) do
      {:ok, task}
    else
      false -> {:error, :invalid_proposal}
      error -> error
    end
  end

  defp review_task(_, _), do: {:error, :invalid_proposal}

  @doc "Confirm a task belongs to this review and matches its submission metadata."
  def paired?(proposal, task) do
    task.id == proposal.result["task_id"] and task.metadata["proposal_id"] == proposal.id and
      source_matches?(proposal, task) and
      case {proposal.kind, task.task_type} do
        pair
        when pair in [{:payment, :payment_review}, {:invoice_import, :invoice_import_review}] ->
          task.source_id == proposal.id

        {:journal_entry, :journal_entry_review} ->
          task.source_id == proposal.result["document_id"]

        _ ->
          false
      end
  end

  defp source_matches?(%{origin: :api} = proposal, task) do
    task.source_type == "financial_proposal" and
      task.metadata["origin"] == "api" and task.metadata["batch_id"] == proposal.batch_id and
      task.metadata["digest"] == proposal.digest and
      task.metadata["action"] == External.action(proposal.kind)
  end

  defp source_matches?(_, _), do: true

  defp lock_proposal(actor, id) do
    find(actor, id, query: [lock: :for_update])
  end

  # The read policy hides other reviewers' drafts, so they look missing.
  defp find(actor, id, extra \\ []) do
    case Finance.get_proposal(id, opts(actor) ++ extra) do
      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} ->
        {:error, :not_found}

      result ->
        result
    end
  end

  defp finish_approval(%{status: :complete} = proposal, _actor, _task), do: {:ok, proposal}

  defp finish_approval(proposal, actor, task) do
    with {:ok, verified} <- Evidence.verify(proposal, actor),
         {:ok, result} <- commit(proposal, actor),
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
         {:ok, _} <- Inbox.resolve_task(task, %{resolved_by_id: actor.user.id}, opts(actor)),
         :ok <- Evidence.attach(saved, actor, verified) do
      {:ok, saved}
    end
  end

  # Refresh company settings after locking the proposal and hold them through
  # settlement. The posting policy handles any separate journal approval.
  defp commit(%{kind: :payment} = proposal, actor) do
    tenant = Repo.one!(from(t in Tenant, where: t.id == ^actor.tenant.id, lock: "FOR SHARE"))
    actor = %{actor | tenant: tenant}

    if proposal.origin == :api,
      do: Deposit.commit(proposal, actor),
      else: Payment.commit(proposal, actor)
  end

  defp commit(%{kind: :invoice_import} = proposal, actor),
    do: InvoiceImport.commit(proposal, actor)

  defp commit(%{kind: :journal_entry} = proposal, actor), do: Journal.commit(proposal, actor)

  @doc "Dismiss through the same Inbox action used for single and bulk review."
  def dismiss(actor, id) do
    with {:ok, actor} <- refresh_actor(actor),
         :ok <- can_write(actor, :manual) do
      dismiss_task(actor, id)
    end
  end

  @doc "Dismiss a claimed API item through the Inbox while the owner edits its batch."
  def dismiss_workspace_item(actor, id) do
    if Repo.in_transaction?(),
      do: dismiss_task(%{actor | bookkeeping_operation: :workspace_dismiss}, id),
      else: {:error, :stale_proposal}
  end

  defp dismiss_task(actor, id) do
    with {:ok, proposal} <- Finance.get_proposal(id, opts(actor)),
         {:ok, task} <- review_task(actor, proposal),
         {:ok, _} <- Inbox.dismiss_task(task, %{resolved_by_id: actor.user.id}, opts(actor)) do
      Finance.get_proposal(id, opts(actor))
    end
  end

  @doc "Mirror dismissal or reopening inside the corresponding Inbox action transaction."
  # Locking the proposal first orders dismissal and reopening against approval.
  def transition_task(previous, task, status) when status in [:dismissed, :draft] do
    with {:ok, actor} <- refresh_actor(previous),
         :ok <- can_write(actor, :manual),
         true <- actor.tenant.id == task.tenant_id,
         {:ok, proposal} <- lock_proposal(actor, task.metadata["proposal_id"]),
         :ok <- review_access(actor, proposal),
         true <- paired?(proposal, task),
         true <- proposal.status in [:draft, :dismissed],
         :ok <- transition_path(actor, proposal, status, previous.bookkeeping_operation),
         :ok <- External.check_reopen(proposal, status) do
      Finance.update_proposal(proposal, %{status: status}, opts(actor))
    else
      false -> {:error, :stale_proposal}
      error -> error
    end
  end

  defp transition_path(actor, %{origin: :api, status: :draft} = p, :dismissed, :workspace_dismiss) do
    if Store.editable_item?(actor, p.id), do: :ok, else: {:error, :stale_proposal}
  end

  defp transition_path(actor, proposal, _, _), do: review_path(actor, proposal, :inbox)

  @doc "Reads only the exact source file explicitly shared as evidence on an authorized proposal."
  def evidence_upload(actor, proposal_id, upload_id) do
    with {:ok, actor} <- refresh_actor(actor),
         {:ok, proposal} <- get(actor, proposal_id),
         true <- proposal.origin != :api or ReviewAccess.allowed?(actor, proposal.kind),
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

  @doc """
  Check whether a person can still review this kind of proposal in the company.
  Private drafts and batch claims lapse with this access, so that submissions
  never wait on someone who has left or changed roles.
  """
  def reviewer?(tenant_id, user_id, kind) do
    case refresh_actor(Actor.new(%{id: user_id}, %{id: tenant_id}, nil)) do
      {:ok, actor} -> ReviewAccess.allowed?(actor, kind)
      _ -> false
    end
  end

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
    outermost? = not Repo.in_transaction?()

    result =
      Repo.transaction(fn ->
        # Deferred integrity checks read the canonical mutation and version
        # under RLS at COMMIT, after with_tenant restores the previous scope.
        if outermost?, do: Repo.put_tenant(actor.tenant.id)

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

  def notify_inbox(actor) do
    Phoenix.PubSub.broadcast(Backfill.PubSub, "inbox:#{actor.tenant.id}", {:inbox_updated, nil})
  end

  @doc """
  Explains to a reviewer why approval failed, naming the invoice balance when
  the payment no longer fits. API clients keep receiving the general reason.
  """
  def failure_message(actor, id, :invalid_payment) do
    with {:ok, %{kind: :payment, payload: %{"invoice_id" => invoice_id} = payload}} <-
           get(actor, id),
         {:ok, invoice} <- Finance.get_canonical_invoice(invoice_id, opts(actor)),
         %Decimal{} = balance <- Payment.invoice_balance(invoice),
         :gt <- Decimal.compare(Decimal.new(payload["amount"]), balance) do
      if Decimal.positive?(balance),
        do:
          "This payment is more than the invoice still owes, which is #{invoice.currency} #{balance}. Dismiss it and submit the right amount.",
        else: "This invoice is already fully paid. If this payment is a duplicate, dismiss it."
    else
      _ -> error_message(:invalid_payment)
    end
  end

  def failure_message(_actor, _id, reason), do: error_message(reason)

  def error_message(:forbidden), do: "Your current access does not allow this action."

  def error_message(:workspace_required),
    do: "This proposal is part of a review batch. Continue in that batch."

  def error_message(:stale_proposal),
    do: "This proposal changed. Reload it and review the latest version."

  def error_message(:duplicate_payment),
    do: "A matching payment exists. Review existing payments before recording another."

  def error_message(:duplicate_invoice), do: "An invoice with this number or PDF already exists."

  def error_message(:invalid_evidence),
    do:
      "The source file is unavailable or has changed. Submit a new proposal with the original file."

  def error_message(:invoice_not_ready),
    do: "Import and approve the linked invoice before recording this payment."

  def error_message(:invalid_dimensions),
    do:
      "The journal needs valid reporting dimensions. Check the company’s dimension requirements before approving this proposal."

  def error_message(:invalid_invoice_policy),
    do:
      "The invoice journal could not be prepared. Check the invoice posting policy and accounts."

  def error_message(:invalid_selection),
    do: "Select up to 100 open invoice and payment proposals."

  def error_message(:invalid_proposal), do: "This action has no financial review available."

  def error_message(:invalid_payment),
    do: "Check the invoice balance, payment amount, currency, date, and receiving account."

  def error_message(:writes_disabled),
    do:
      "Assistant accounting actions are temporarily disabled. Existing proposals remain available."

  def error_message(error) when is_binary(error), do: error

  def error_message(_),
    do: "The request could not be completed. Review the details and try again."
end
