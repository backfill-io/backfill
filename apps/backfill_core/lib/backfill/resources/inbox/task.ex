# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Inbox.Task do
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.FinancialProposals

  @moduledoc """
  Ash resource for inbox tasks.

  An inbox task represents a work item requiring user attention, such as:
  - Uncategorized bank transactions
  - Import errors (quarantine items)
  - CSV imports needing review
  - Policy execution failures (journal entry creation errors)
  - Uploaded documents needing extraction review

  ## Task Types

  - `:uncategorized_transaction` - Bank transaction needs categorization
  - `:bank_amount_change` - Bank feed differs from a posted transaction
  - `:import_error` - Failed import/quarantine item
  - `:csv_review` - CSV import needs review/mapping
  - `:ai_question` - AI needs clarification from user
  - `:ai_automation` - Scheduled automation needs input (future)
  - `:policy_failure` - Policy execution failed to create journal entry
  - `:document_review` - Uploaded document needs extraction review

  ## Status Lifecycle

  - `:open` - New task, not yet addressed
  - `:in_progress` - User is actively working on it
  - `:resolved` - Task completed successfully
  - `:dismissed` - Task dismissed without resolution
  - `:snoozed` - Task deferred until `snoozed_until`
  """
  use Ash.Resource,
    domain: Backfill.Domains.Inbox,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  use Backfill.ResourceRls

  use Backfill.ResourcePolicy,
    write_actions: [
      :create,
      :update,
      :destroy,
      :start,
      :resolve,
      :auto_resolve,
      :dismiss,
      :snooze,
      :unsnooze,
      :reopen
    ]

  policies do
    policy action(:stage_proposal) do
      authorize_if({Backfill.FinancialProposals.Submitter, []})
    end
  end

  postgres do
    table("inbox_tasks")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id, writable?: true)
    attribute(:tenant_id, :uuid, allow_nil?: false)

    # Task identification
    attribute :task_type, :atom do
      constraints(
        one_of: [
          :uncategorized_transaction,
          :bank_amount_change,
          :import_error,
          :csv_review,
          :ai_question,
          :ai_automation,
          :policy_failure,
          :document_review,
          :journal_entry_review,
          :payment_review,
          :invoice_import_review
        ]
      )

      allow_nil?(false)
    end

    # Status lifecycle
    attribute :status, :atom do
      constraints(one_of: [:open, :in_progress, :resolved, :dismissed, :snoozed])
      default(:open)
      allow_nil?(false)
    end

    # Priority for ordering
    attribute :priority, :atom do
      constraints(one_of: [:high, :normal, :low])
      default(:normal)
      allow_nil?(false)
    end

    # Polymorphic reference to source record
    attribute(:source_type, :string)
    attribute(:source_id, :uuid)

    # Task content
    attribute(:title, :string, allow_nil?: false)
    attribute(:description, :string)
    attribute(:metadata, :map, default: %{})

    # Resolution tracking
    attribute(:resolved_at, :utc_datetime_usec)
    attribute(:resolved_by_id, :uuid)

    attribute :resolution_type, :atom do
      constraints(one_of: [:completed, :dismissed, :auto_resolved])
    end

    attribute(:resolution_notes, :string)

    # Snooze support
    attribute(:snoozed_until, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  relationships do
    belongs_to(:tenant, Backfill.Resources.Tenant,
      attribute_type: :uuid,
      source_attribute: :tenant_id
    )

    # Note: resolved_by_id references Backfill.Accounts.User (Ecto schema, not Ash resource)
    # The relationship is intentionally not defined here since User is not an Ash resource.
  end

  actions do
    defaults([:read, :destroy])

    create :stage_proposal do
      accept([:id, :tenant_id, :task_type, :source_id, :title, :description, :metadata])
      change(set_attribute(:source_type, "financial_proposal"))
      validate(one_of(:task_type, [:invoice_import_review, :payment_review]))
    end

    create :create do
      primary?(true)

      accept([
        :tenant_id,
        :task_type,
        :status,
        :priority,
        :source_type,
        :source_id,
        :title,
        :description,
        :metadata
      ])
    end

    update :update do
      accept([:status, :priority, :title, :description, :metadata])
    end

    update :start do
      change(set_attribute(:status, :in_progress))
    end

    update :resolve do
      change(fn changeset, context ->
        result =
          case changeset.data.task_type do
            :journal_entry_review ->
              Ledger.read_one_journal_entry(changeset.data.source_id,
                tenant: changeset.data.tenant_id,
                actor: context.actor
              )

            type when type in [:payment_review, :invoice_import_review] ->
              Finance.get_proposal(changeset.data.source_id,
                tenant: changeset.data.tenant_id,
                actor: context.actor
              )

            _ ->
              :not_a_draft
          end

        case {changeset.data.task_type, result} do
          {_, :not_a_draft} ->
            changeset

          {:journal_entry_review, {:ok, %{status: :posted}}} ->
            changeset

          {:payment_review, {:ok, %{kind: :payment, status: :complete}}} ->
            changeset

          {:invoice_import_review, {:ok, %{kind: :invoice_import, status: :complete}}} ->
            changeset

          {:invoice_import_review, _} ->
            Ash.Changeset.add_error(changeset,
              field: :status,
              message: "review and import the invoice before resolving this task"
            )

          {type, _} ->
            message =
              if type == :payment_review,
                do: "review and record the payment before resolving this task",
                else: "review and post the journal entry before resolving this task"

            Ash.Changeset.add_error(changeset, field: :status, message: message)
        end
      end)

      require_atomic?(false)
      accept([:resolution_notes])
      argument(:resolved_by_id, :uuid)

      # Terminal-state guard: a dismissed task cannot be resolved. Enforced here
      # (not just in the MCP tool) so every caller — LiveView, API, workers —
      # is protected from rewriting the opposite terminal state.
      change(fn changeset, _context ->
        if changeset.data.status == :dismissed do
          Ash.Changeset.add_error(changeset,
            field: :status,
            message: "cannot resolve a dismissed task"
          )
        else
          changeset
        end
      end)

      change(set_attribute(:status, :resolved))
      change(set_attribute(:resolution_type, :completed))
      change(set_attribute(:resolved_at, &DateTime.utc_now/0))

      change(fn changeset, _context ->
        case Ash.Changeset.get_argument(changeset, :resolved_by_id) do
          nil -> changeset
          id -> Ash.Changeset.change_attribute(changeset, :resolved_by_id, id)
        end
      end)
    end

    update :auto_resolve do
      accept([:resolution_notes])

      change(set_attribute(:status, :resolved))
      change(set_attribute(:resolution_type, :auto_resolved))
      change(set_attribute(:resolved_at, &DateTime.utc_now/0))
    end

    update :dismiss do
      change(fn changeset, context -> sync_proposal(changeset, context.actor, :dismissed) end)
      require_atomic?(false)
      accept([:resolution_notes])
      argument(:resolved_by_id, :uuid)

      # Terminal-state guard: a resolved task cannot be dismissed. Enforced here
      # (not just in the MCP tool) so every caller — LiveView, API, workers —
      # is protected from rewriting the opposite terminal state.
      change(fn changeset, _context ->
        if changeset.data.status == :resolved do
          Ash.Changeset.add_error(changeset,
            field: :status,
            message: "cannot dismiss a resolved task"
          )
        else
          changeset
        end
      end)

      change(set_attribute(:status, :dismissed))
      change(set_attribute(:resolution_type, :dismissed))
      change(set_attribute(:resolved_at, &DateTime.utc_now/0))

      change(fn changeset, _context ->
        case Ash.Changeset.get_argument(changeset, :resolved_by_id) do
          nil -> changeset
          id -> Ash.Changeset.change_attribute(changeset, :resolved_by_id, id)
        end
      end)
    end

    update :snooze do
      require_atomic?(false)
      argument(:until, :utc_datetime_usec, allow_nil?: false)

      change(set_attribute(:status, :snoozed))

      change(fn changeset, _context ->
        until = Ash.Changeset.get_argument(changeset, :until)
        Ash.Changeset.change_attribute(changeset, :snoozed_until, until)
      end)
    end

    update :unsnooze do
      change(set_attribute(:status, :open))
      change(set_attribute(:snoozed_until, nil))
    end

    update :reopen do
      require_atomic?(false)
      change(fn changeset, context -> sync_proposal(changeset, context.actor, :draft) end)
      change(set_attribute(:status, :open))
      change(set_attribute(:resolved_at, nil))
      change(set_attribute(:resolved_by_id, nil))
      change(set_attribute(:resolution_type, nil))
      change(set_attribute(:resolution_notes, nil))
    end

    read :open_tasks do
      filter(expr(status in [:open, :in_progress]))

      prepare(fn query, _ ->
        query
        |> Ash.Query.sort(
          priority: {:asc, %{order: [:high, :normal, :low]}},
          inserted_at: :asc
        )
      end)
    end

    read :by_type do
      argument(:task_type, :atom, allow_nil?: false)

      filter(expr(task_type == ^arg(:task_type) and status in [:open, :in_progress]))

      prepare(fn query, _ ->
        query
        |> Ash.Query.sort(
          priority: {:asc, %{order: [:high, :normal, :low]}},
          inserted_at: :asc
        )
      end)
    end

    read :for_source do
      argument(:source_type, :string, allow_nil?: false)
      argument(:source_id, :uuid, allow_nil?: false)

      filter(expr(source_type == ^arg(:source_type) and source_id == ^arg(:source_id)))
    end

    read :snoozed_due do
      filter(expr(status == :snoozed and snoozed_until <= ^DateTime.utc_now()))
    end

    read :count_open do
      filter(expr(status in [:open, :in_progress]))

      prepare(fn query, _ ->
        Ash.Query.aggregate(query, :count, :count)
      end)
    end
  end

  calculations do
    calculate(
      :is_overdue,
      :boolean,
      expr(status == :snoozed and snoozed_until <= ^DateTime.utc_now())
    )
  end

  defp sync_proposal(
         %{data: %{task_type: type, metadata: %{"proposal_id" => id}}} = changeset,
         actor,
         status
       )
       when type in [:journal_entry_review, :payment_review, :invoice_import_review] do
    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      case FinancialProposals.transition_task(actor, changeset.data, status) do
        {:ok, _} ->
          changeset

        {:error, _} ->
          Ash.Changeset.add_error(changeset,
            field: :status,
            message: "proposal is no longer available for review"
          )
      end
    end)
    |> notify_transition(actor, id)
  end

  defp sync_proposal(changeset, _actor, _status), do: changeset

  # The enclosing operator edit owns the commit and notification.
  defp notify_transition(changeset, %{bookkeeping_operation: :workspace_dismiss}, _),
    do: changeset

  defp notify_transition(changeset, actor, id) do
    Ash.Changeset.after_transaction(changeset, fn _changeset, result ->
      with {:ok, _} <- result,
           {:ok, proposal} <- Finance.get_proposal(id, tenant: actor.tenant.id, actor: actor) do
        FinancialProposals.notify(actor, proposal)
      end

      result
    end)
  end
end
