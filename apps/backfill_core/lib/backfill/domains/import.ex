# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Domains.Import do
  @moduledoc """
  Domain for import and sync tracking resources.

  Includes import jobs, sync cursors, deduplication records, and uploads.
  """
  use Ash.Domain, otp_app: :backfill_core

  authorization do
    authorize(:when_requested)
  end

  resources do
    resource Backfill.Resources.ImportJob do
      define(:create_import_job, action: :create)
      define(:get_import_job, action: :read, get_by: [:id])
      define(:start_import_job, action: :start)
      define(:renew_import_job_execution, action: :renew_execution)
      define(:configure_import_schedule, action: :configure_schedule)
      define(:pause_import_job, action: :pause)
      define(:resume_import_job, action: :resume)
      define(:complete_import_job, action: :complete)
      define(:fail_import_job, action: :fail)
      define(:cancel_import_job, action: :cancel)
      define(:record_import_progress, action: :record_progress)
      define(:list_pending_scheduled_imports, action: :pending_scheduled)

      define(:list_imports_by_connection,
        action: :by_connection,
        args: [:connector, :connection_id]
      )

      define(:list_scheduled_for_connection,
        action: :scheduled_for_connection,
        args: [:connector, :connection_id]
      )
    end

    resource Backfill.Resources.RealtimeImportDedup do
      define(:create_dedup, action: :create)
      define(:list_dedups, action: :read)
    end

    resource(Backfill.Resources.BatchImportDedup)

    resource Backfill.Resources.TenantSyncCursor do
      define(:get_sync_cursor, action: :for_stream, args: [:connector, :connection_id, :stream])
      define(:create_sync_cursor, action: :create)
      define(:update_sync_cursor, action: :update)
      define(:advance_sync_cursor, action: :advance_cursor)
      define(:reset_sync_cursor, action: :reset_cursor)
    end

    resource Backfill.Resources.Upload do
      define(:stage_proposal_evidence,
        action: :stage_proposal_evidence,
        default_options: [authorize?: true]
      )

      define(:create_upload, action: :create)
      define(:get_upload, action: :read, get_by: [:id])
      define(:mark_upload_uploaded, action: :mark_uploaded)
      define(:mark_upload_committed, action: :mark_committed)
      define(:mark_document_extraction_committed, action: :mark_document_extraction_committed)
      define(:mark_upload_failed, action: :mark_failed)

      define(:list_uploads,
        action: :list_for_tenant,
        args: [{:optional, :upload_type}, {:optional, :status}]
      )

      define(:search_uploads, action: :search_by_filename, args: [:search])
      define(:soft_delete_upload, action: :soft_delete)
    end

    resource Backfill.Resources.QuarantineRecord do
      define(:create_quarantine_record, action: :create)
      define(:list_quarantine_records, action: :read)
    end
  end
end
