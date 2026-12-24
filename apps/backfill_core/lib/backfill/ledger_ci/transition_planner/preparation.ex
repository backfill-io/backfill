# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.LedgerCI.TransitionPlanner.Preparation do
  @moduledoc """
  Resolves production policy inputs for the pure transition planner.

  This is the planner's only impure boundary. It uses the same registry,
  exclusivity rules, posting-mode and approval settings, manifest resolver, and
  policy execution implementation as `Backfill.Policies.Engine`.
  """

  alias Backfill.ApprovalSettings
  alias Backfill.LedgerCI.{ExecutionManifests, SnapshotTransaction}
  alias Backfill.Policies.{Config, Execution, Registry}
  alias Backfill.Resources.Tenant

  require Ash.Query

  @type bundle :: Backfill.LedgerCI.TransitionPlanner.policy_bundle()

  @doc "Resolves all conflict-filtered policies and immutable inputs for a version."
  @spec prepare(map(), keyword()) :: {:ok, [bundle()]} | {:error, term()}
  def prepare(canonical_version, opts \\ []) do
    preview? = Keyword.get(opts, :preview?, true)

    SnapshotTransaction.run(canonical_version.tenant_id, fn ->
      tenant = load_tenant(canonical_version.tenant_id)

      document = %{
        document_type: canonical_version.document_type,
        tenant_id: canonical_version.tenant_id,
        id: canonical_version.document_id
      }

      document
      |> Registry.list_applicable_to_document()
      |> Registry.resolve_conflicts(document)
      |> Enum.map(&prepare_bundle(&1, canonical_version, tenant, preview?))
    end)
  end

  defp prepare_bundle(policy_meta, canonical_version, tenant, preview?) do
    posting_mode =
      Config.get_posting_mode(policy_meta, tenant, canonical_version.document_type)

    %{components: manifest, execution_config: execution_config} =
      ExecutionManifests.resolve(
        canonical_version,
        policy_meta,
        tenant,
        posting_mode
      )

    approval_required? =
      ApprovalSettings.requires_approval?(tenant, canonical_version.document_type)

    bundle = %{
      version_id: canonical_version.id,
      policy_meta: policy_meta,
      posting_mode: posting_mode,
      approval_required?: approval_required?,
      execution_config: execution_config,
      manifest: manifest
    }

    if preview? and
         not ApprovalSettings.unapproved_document?(
           canonical_version.document_type,
           canonical_version.payload,
           approval_required?
         ) do
      Map.put(
        bundle,
        :execution_result,
        Execution.run(
          policy_meta.module,
          canonical_version,
          tenant,
          posting_mode,
          execution_config
        )
      )
    else
      bundle
    end
  end

  defp load_tenant(tenant_id) do
    Tenant
    |> Ash.Query.filter(id == ^tenant_id)
    |> Ash.read_one!(tenant: tenant_id)
  end
end
