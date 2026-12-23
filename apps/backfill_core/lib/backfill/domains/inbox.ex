# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Domains.Inbox do
  @moduledoc """
  Domain for the Finance Inbox.

  The inbox is a unified task management interface for finance-related items
  requiring user attention. It provides:

  - Task queue with priority ordering
  - Task lifecycle management (open → in_progress → resolved/dismissed)

  ## Task Types

  - `:uncategorized_transaction` - Bank transaction needs categorization
  - `:bank_amount_change` - Bank feed differs from a posted transaction
  - `:import_error` - Failed import/quarantine item
  - `:csv_review` - CSV import needs review/mapping
  - `:policy_failure` - Policy execution failed to create journal entry
  - `:document_review` - Uploaded document needs extraction review
  """
  use Ash.Domain, otp_app: :backfill_core

  authorization do
    authorize(:when_requested)
  end

  alias Backfill.Resources.Inbox.Task

  require Ash.Query
  import Ash.Expr

  @doc """
  Counts the number of open tasks (status: open or in_progress).
  """
  def count_open_tasks(opts \\ []) do
    Task
    |> Ash.Query.filter(expr(status in [:open, :in_progress]))
    |> Ash.count(opts)
  end

  resources do
    resource Backfill.Resources.Inbox.Task do
      define(:stage_proposal_task, action: :stage_proposal, default_options: [authorize?: true])
      define(:create_task, action: :create)
      define(:get_task, action: :read, get_by: [:id])
      define(:list_tasks, action: :read)
      define(:list_open_tasks, action: :open_tasks)
      define(:list_tasks_by_type, action: :by_type, args: [:task_type])

      define(:get_task_for_source,
        action: :for_source,
        args: [:source_type, :source_id],
        get?: true,
        not_found_error?: false
      )

      define(:list_snoozed_due, action: :snoozed_due)
      define(:update_task, action: :update)
      define(:start_task, action: :start)
      define(:resolve_task, action: :resolve)
      define(:auto_resolve_task, action: :auto_resolve)
      define(:dismiss_task, action: :dismiss)
      define(:snooze_task, action: :snooze)
      define(:unsnooze_task, action: :unsnooze)
      define(:reopen_task, action: :reopen)
      define(:delete_task, action: :destroy)
    end
  end
end
