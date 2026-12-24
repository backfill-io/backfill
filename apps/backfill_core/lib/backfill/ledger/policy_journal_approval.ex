# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.PolicyJournalApproval do
  @moduledoc """
  Human review of generated journals. A correction always posts its reversal
  and replacement together, leaving the original policy lineage intact.
  """
  import Ecto.Query
  alias Backfill.Accounts.User
  alias Backfill.{Actor, Permissions, Repo}
  alias Backfill.Domains.{Ledger, Workflow}
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Ledger.PolicyJournalApproval.Review
  alias Backfill.Policies.Transition
  alias Backfill.Resources.Finance.JournalEntry
  alias Backfill.Resources.{Tenant, TenantUser}

  def reviewer?(
        %Actor{
          user: %{id: user_id},
          tenant: %{id: tenant_id},
          tenant_user: %{id: id, user_id: user_id, tenant_id: tenant_id, invite_status: :accepted},
          scopes: nil,
          api_client_id: nil,
          impersonator: nil,
          is_system_admin: false
        } = actor
      )
      when is_binary(id) and is_binary(user_id) and is_binary(tenant_id) do
    Permissions.has_permission?(actor, "ledger:write") and
      Permissions.has_permission?(actor, "finance:read")
  end

  def reviewer?(_), do: false

  @doc "Review a standalone draft or both halves of a correction from either draft ID."
  def review(actor, entry_id) do
    with_review(actor, entry_id, fn _actor, review -> {:ok, review} end)
  end

  @doc "Approve exactly the reviewed entries. Repeated or obsolete approvals are rejected."
  def approve(actor, entry_id, digest, opts \\ []) do
    result =
      with_review(actor, entry_id, fn current, review ->
        if review.digest == digest do
          post_review(current, review, opts)
        else
          {:error, :stale_review}
        end
      end)

    case result do
      {:ok, {entry, notifications}} ->
        Ash.Notifier.notify(notifications)
        {:ok, entry}

      {:error, reason} ->
        if PeriodLock.period_closed?(reason), do: {:error, :period_closed}, else: result
    end
  end

  # Only use the first lookup to choose the lock. Reload the complete review,
  # including current membership and source version, after any wait.
  defp with_review(actor, id, fun) do
    with true <- reviewer?(actor),
         {:ok, document_id} <- source_document(actor.tenant.id, id) do
      Transition.with_document_lock(actor.tenant.id, document_id, fn ->
        transact(actor, document_id, id, fun)
      end)
    else
      false -> {:error, :forbidden}
      error -> error
    end
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] in [
           :serialization_failure,
           :deadlock_detected,
           :lock_not_available
         ],
         do: {:error, :busy},
         else: reraise(error, __STACKTRACE__)
  end

  defp transact(actor, document_id, id, fun) do
    Repo.transact(fn ->
      Repo.put_tenant(actor.tenant.id)
      :ok = Repo.document_version_xact_lock(actor.tenant.id, document_id)

      with {:ok, current} <- current_reviewer(actor),
           {:ok, review} <- Review.load(current, document_id, id) do
        fun.(current, review)
      end
    end)
  end

  defp source_document(tenant_id, id) do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         doc when is_binary(doc) <-
           Repo.with_tenant(tenant_id, fn ->
             Repo.one(
               from(j in JournalEntry,
                 where:
                   j.tenant_id == ^tenant_id and j.id == ^id and j.lineage_kind == :policy_run,
                 select: j.canonical_document_id
               )
             )
           end) do
      {:ok, doc}
    else
      _ -> {:error, :not_found}
    end
  end

  defp current_reviewer(actor) do
    with %User{deactivated_at: nil} = user <-
           Repo.one(from(u in User, where: u.id == ^actor.user.id, lock: "FOR SHARE")),
         %Tenant{} = tenant <-
           Repo.one(from(t in Tenant, where: t.id == ^actor.tenant.id, lock: "FOR SHARE")),
         %TenantUser{} = membership <-
           Repo.one(
             from(m in TenantUser,
               where:
                 m.id == ^actor.tenant_user.id and m.user_id == ^user.id and
                   m.tenant_id == ^tenant.id,
               lock: "FOR SHARE"
             )
           ),
         current = Actor.new(user, tenant, membership),
         true <- reviewer?(current) do
      {:ok, %{current | ip_address: actor.ip_address}}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp post_review(actor, review, opts) do
    options = [
      actor: actor,
      tenant: actor.tenant.id,
      authorize?: true,
      return_notifications?: true
    ]

    context = period_context(opts)

    with {:ok, changes} <- reverse_original(review, options, context),
         {:ok, entry, notifications} <- post(review.entry, review.digest, options, context) do
      {:ok, {%{entry | lines: review.entry.lines}, changes ++ notifications}}
    end
  end

  defp reverse_original(%{original: nil}, _, _), do: {:ok, []}

  defp reverse_original(review, options, context) do
    with {:ok, reversal, posted} <- post(review.reversal, review.digest, options, context),
         {:ok, _, reversed} <- Ledger.mark_reversed_journal_entry(review.original, options),
         # A ledger writer may complete this locked run as part of the reversal
         # without general write access to policy runs.
         {:ok, _, completed} <-
           Workflow.complete_reversal_policy_run(
             review.original_run,
             %{reversal_entry_id: reversal.id},
             Keyword.put(options, :authorize?, false)
           ) do
      {:ok, posted ++ reversed ++ completed}
    end
  end

  defp post(entry, digest, options, context) do
    entry
    |> Ash.Changeset.for_update(:approve_policy, %{},
      actor: options[:actor],
      tenant: entry.tenant_id,
      context: context,
      private_arguments: %{review_digest: digest}
    )
    |> Ash.update(options)
  end

  # Only accept the interactive password override. Never forward arbitrary
  # Ash context, internal override tokens or audit instructions.
  defp period_context(opts) do
    case opts[:context] do
      %{period_unlock: {:password, password}} when is_binary(password) ->
        PeriodLock.context_for_password(password, reason: "Approve policy journal") || %{}

      _ ->
        %{}
    end
  end

  def error_message(:forbidden),
    do: "An active company member with ledger write access must approve this journal."

  def error_message(:not_found), do: "This journal is unavailable."

  def error_message(:stale_review),
    do: "The journal or its source changed. Review the latest draft."

  def error_message(:busy), do: "This journal is being updated. Review it again."
  def error_message(:period_closed), do: "The accounting period is closed."

  def error_message(:unsupported_workflow),
    do: "Currency revaluations require a separate reversal schedule and cannot be posted here."

  def error_message(:invalid_draft),
    do:
      "This journal is incomplete or no longer matches its policy run. Check the source document."

  def error_message(:invalid_dimensions),
    do: "Check required dimensions on the source document before posting."

  def error_message(_), do: "The journal could not be approved. Review it again."
end
