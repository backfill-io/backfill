# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Assistant.Proposal do
  @moduledoc "Shared review record binding a proposed action to its exact payload and result."
  use Ash.Resource,
    domain: Backfill.Domains.Assistant,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy

  postgres do
    table("assistant_proposals")
    repo(Backfill.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:tenant_id, :uuid, allow_nil?: false)
    attribute(:conversation_id, :uuid, allow_nil?: false)
    attribute(:message_id, :uuid, allow_nil?: false)
    attribute(:command_key, :string, allow_nil?: false)

    attribute(:kind, :atom,
      constraints: [
        one_of: [
          :journal_entry,
          :invoice,
          :payment,
          :category,
          :invoice_extraction,
          :bank_categorization
        ]
      ],
      allow_nil?: false
    )

    attribute(:payload, :map, allow_nil?: false)
    attribute(:digest, :string, allow_nil?: false)
    attribute(:status, :atom, default: :draft, constraints: [one_of: [:draft, :complete]])
    attribute(:result, :map, default: %{})
    attribute(:evidence, :map, default: %{})
    timestamps(type: :utc_datetime_usec)
  end

  identities do
    identity(:unique_command, [:tenant_id, :command_key])
  end

  actions do
    defaults([:read])

    create :create do
      accept([
        :tenant_id,
        :conversation_id,
        :message_id,
        :command_key,
        :kind,
        :status,
        :payload,
        :digest,
        :result,
        :evidence
      ])
    end

    update :update do
      accept([:payload, :digest, :status, :result])
    end
  end
end
