# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.Proposal do
  @moduledoc "Shared review record binding a proposed action to its exact payload and result."
  use Ash.Resource,
    domain: Backfill.Domains.Finance,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  use Backfill.ResourceRls
  use Backfill.ResourcePolicy, write_actions: []

  policies do
    # Operator drafts stay private to the person reviewing them. Applied
    # changes are company evidence.
    policy action_type(:read) do
      authorize_if(
        expr(origin != :operator or status == :complete or proposed_by_id == ^actor([:user, :id]))
      )
    end

    policy action([:create, :update]) do
      authorize_if({Backfill.Checks.HasPermission, permission: "finance:write"})
      authorize_if({Backfill.FinancialProposals.ReviewAccess, []})
    end

    policy action(:submit_external) do
      authorize_if({Backfill.FinancialProposals.Submitter, []})
    end
  end

  postgres do
    # Retain existing proposal IDs, tenant policies and command identities across the move.
    table("assistant_proposals")
    repo(Backfill.Repo)

    check_constraints do
      check_constraint(:origin, "assistant_proposals_origin_check",
        check: """
        (origin = 'assistant' AND api_client_id IS NULL AND conversation_id IS NOT NULL AND message_id IS NOT NULL)
        OR (origin = 'manual' AND api_client_id IS NULL AND kind = 'payment' AND proposed_by_id IS NOT NULL
            AND conversation_id IS NULL AND message_id IS NULL)
        OR (origin = 'operator' AND proposed_by_id IS NOT NULL AND api_client_id IS NULL
            AND kind IN ('invoice_import', 'payment', 'journal_entry', 'bank_category', 'bank_deposit')
            AND conversation_id IS NULL AND message_id IS NULL)
        OR (origin = 'api' AND api_client_id IS NOT NULL AND proposed_by_id IS NULL
            AND kind IN ('invoice_import', 'payment') AND conversation_id IS NULL AND message_id IS NULL)
        """
      )
    end
  end

  multitenancy do
    strategy(:attribute)
    attribute(:tenant_id)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:tenant_id, :uuid, allow_nil?: false)

    attribute(:origin, :atom,
      allow_nil?: false,
      default: :assistant,
      constraints: [one_of: [:assistant, :manual, :api, :operator]]
    )

    attribute(:api_client_id, :uuid)
    attribute(:batch_id, :string, constraints: [max_length: 120])
    attribute(:proposed_by_id, :uuid)
    attribute(:approved_by_id, :uuid)
    attribute(:conversation_id, :uuid)
    attribute(:message_id, :uuid)
    attribute(:command_key, :string, allow_nil?: false)

    attribute(:kind, :atom,
      constraints: [
        one_of: [
          :journal_entry,
          :invoice,
          :invoice_import,
          :payment,
          :category,
          :invoice_extraction,
          :bank_deposit,
          :bank_category,
          :bank_categorization
        ]
      ],
      allow_nil?: false
    )

    attribute(:payload, :map, allow_nil?: false)
    attribute(:digest, :string, allow_nil?: false)

    attribute(:status, :atom,
      default: :draft,
      constraints: [one_of: [:draft, :complete, :dismissed]]
    )

    attribute(:result, :map, default: %{})
    attribute(:evidence, :map, default: %{})
    timestamps(type: :utc_datetime_usec)
  end

  identities do
    identity(:unique_command, [:tenant_id, :command_key])
  end

  actions do
    defaults([:read])

    create :submit_external do
      accept([:tenant_id, :command_key, :kind, :payload, :digest, :result, :evidence, :batch_id])
      change(set_attribute(:origin, :api))

      change(fn changeset, context ->
        Ash.Changeset.change_attribute(
          changeset,
          :api_client_id,
          context.actor && context.actor.api_client_id
        )
      end)

      validate(one_of(:kind, [:invoice_import, :payment]))
    end

    create :create do
      primary?(true)

      accept([
        :tenant_id,
        :origin,
        :proposed_by_id,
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

      validate(one_of(:origin, [:manual, :assistant, :operator]))
      validate(present(:proposed_by_id), where: attribute_equals(:origin, :operator))

      validate(present([:conversation_id, :message_id]),
        where: attribute_equals(:origin, :assistant)
      )

      validate(absent([:conversation_id, :message_id]), where: attribute_equals(:origin, :manual))
      validate(present(:proposed_by_id), where: attribute_equals(:origin, :manual))
      validate(attribute_equals(:kind, :payment), where: attribute_equals(:origin, :manual))
    end

    update :update do
      accept([:payload, :digest, :status, :result, :approved_by_id])
    end
  end
end
