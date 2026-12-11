# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Domains.Document do
  @moduledoc """
  Domain for document versioning and lineage resources.

  Includes canonical versions, document lines, source payloads, and document edges
  for tracking document history and relationships.
  """
  use Ash.Domain, otp_app: :backfill_core

  authorization do
    authorize(:when_requested)
  end

  resources do
    resource Backfill.Resources.CanonicalVersion do
      define(:get_canonical_document_version, action: :read, get_by: [:id])
      define(:load_document_detail, action: :load_document_detail, args: [:document_id])
      define(:list_document_versions, action: :list_for_document, args: [:document_id])
      define(:get_latest_document_version, action: :get_latest_for_document, args: [:document_id])
      define(:get_document_version_at, action: :get_at_time, args: [:document_id, :as_of])

      define(:compare_versions,
        action: :compare_versions,
        args: [:base_version_id, :target_version_id]
      )

      define(:create_tombstone, action: :create_tombstone, args: [:document_id, :tenant_id])
      define(:supersede_version, action: :supersede, args: [:superseding_version_id])
      define(:void_version, action: :void, args: [:reason])
      define(:amend_version, action: :amend)
      define(:archive_version, action: :archive)
    end

    resource(Backfill.Resources.DocumentLine)

    resource Backfill.Resources.SourcePayload do
      define(:create_source_payload, action: :create)
      define(:get_source_payload_for_version, action: :for_version, args: [:version_id])

      define(:list_source_payloads_by_event,
        action: :by_source_event,
        args: [:source_system, :source_event_id]
      )

      define(:list_source_payloads_by_hash, action: :by_payload_hash, args: [:payload_hash])
    end

    resource Backfill.Resources.Attachment do
      define(:create_attachment, action: :create)
      define(:get_attachment, action: :get_by_id, args: [:id])

      define(:list_attachments_for_record,
        action: :list_for_record,
        args: [:record_type, :record_id]
      )

      define(:destroy_attachment, action: :destroy)
    end

    resource Backfill.Resources.DocumentEdge do
      define(:create_document_edge, action: :create)
      define(:get_edges_for_document, action: :for_document, args: [:document_id])
      define(:get_edges_from_document, action: :from_document, args: [:document_id])
      define(:get_edges_to_document, action: :to_document, args: [:document_id])
      define(:get_edges_by_type, action: :by_type, args: [:edge_type])
      define(:get_bank_mutation_links, action: :bank_mutation_links, args: [:document_ids])
      define(:update_document_edge_metadata, action: :update_metadata)
      define(:destroy_document_edge, action: :destroy)
    end
  end
end
