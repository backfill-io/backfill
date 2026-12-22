# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Upload do
  @moduledoc """
  Ash resource representing an uploaded file for document extraction,
  attachments, and File Cabinet tracking.
  """

  require Ash.Query

  use Ash.Resource,
    domain: Backfill.Domains.Import,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  use Backfill.ResourceRls

  use Backfill.ResourcePolicy,
    write_actions: [
      :create,
      :soft_delete,
      :mark_uploaded,
      :mark_committed,
      :mark_document_extraction_committed,
      :mark_failed
    ]

  policies do
    policy action(:stage_proposal_evidence) do
      authorize_if({Backfill.FinancialProposals.Submitter, [operator: true]})
    end

    policy action_type([:read, :update, :destroy]) do
      authorize_if({Backfill.Uploads.PrivateAccess, []})
    end

    policy action_type([:create, :update]) do
      authorize_if({Backfill.Uploads.PrivateMetadata, []})
    end
  end

  postgres do
    table("uploads")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id, writable?: true)
    attribute(:tenant_id, :uuid, allow_nil?: false)

    attribute(:filename, :string, allow_nil?: false)
    attribute(:content_type, :string)
    attribute(:byte_size, :integer)
    attribute(:sha256, :string)

    attribute(:status, :atom,
      constraints: [one_of: [:pending, :uploaded, :committed, :failed, :deleted]],
      default: :pending,
      allow_nil?: false
    )

    attribute(:storage_path, :string)
    attribute(:meta, :map, default: %{}, allow_nil?: false)

    # Legacy optional linkage for import job orchestration.
    attribute(:import_job_id, :uuid)

    timestamps(type: :utc_datetime_usec)
  end

  actions do
    defaults([:read])

    create :stage_proposal_evidence do
      accept([:id, :tenant_id, :filename, :content_type, :storage_path, :byte_size, :sha256])
      change(set_attribute(:status, :committed))
      change(set_attribute(:meta, %{"purpose" => "financial_proposal"}))
    end

    create :create do
      primary?(true)
      accept([:tenant_id, :filename, :content_type, :meta])
    end

    read :list_for_tenant do
      argument(:upload_type, :string)
      argument(:status, :atom)

      filter(expr(status != :deleted))

      prepare(fn query, _ ->
        query =
          case Ash.Query.get_argument(query, :upload_type) do
            nil -> query
            "" -> query
            type -> Ash.Query.filter(query, meta["upload_type"] == ^type)
          end

        case Ash.Query.get_argument(query, :status) do
          nil -> query
          status -> Ash.Query.filter(query, status == ^status)
        end
      end)
    end

    read :search_by_filename do
      argument(:search, :string, allow_nil?: false)

      filter(expr(status != :deleted))

      prepare(fn query, _ ->
        search = Ash.Query.get_argument(query, :search)
        Ash.Query.filter(query, contains(filename, ^search))
      end)
    end

    update :soft_delete do
      require_atomic?(false)

      change(fn changeset, _ ->
        Ash.Changeset.change_attribute(changeset, :status, :deleted)
      end)
    end

    update :mark_uploaded do
      accept([:byte_size, :sha256, :storage_path])
      require_atomic?(false)

      change(fn changeset, _ ->
        Ash.Changeset.change_attribute(changeset, :status, :uploaded)
      end)
    end

    update :mark_committed do
      accept([:import_job_id])
      require_atomic?(false)

      change(fn changeset, _ ->
        Ash.Changeset.change_attribute(changeset, :status, :committed)
      end)
    end

    update :mark_document_extraction_committed do
      accept([:meta])
      require_atomic?(false)

      change(fn changeset, _ ->
        Ash.Changeset.change_attribute(changeset, :status, :committed)
      end)
    end

    update :mark_failed do
      accept([:meta])
      require_atomic?(false)

      change(fn changeset, _ ->
        Ash.Changeset.change_attribute(changeset, :status, :failed)
      end)
    end
  end
end
