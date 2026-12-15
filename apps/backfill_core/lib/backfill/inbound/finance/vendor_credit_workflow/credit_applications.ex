# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.VendorCreditWorkflow.CreditApplications do
  @moduledoc false

  import Ecto.Query
  alias Backfill.ApprovalSettings
  alias Backfill.Finance.CreditBalance
  alias Backfill.Money.Currency
  alias Backfill.Provenance.ResourcePropagation
  alias Backfill.Provenance.Specs.VendorCredit, as: VendorCreditSpec
  alias Backfill.Provenance.VendorCreditApplication
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalMutation
  alias Backfill.Resources.DocumentEdge
  alias Backfill.Resources.Finance.VendorBill
  alias Backfill.TenantContext

  def prepare_create(tenant, event, payload, opts) do
    case Keyword.pop(opts, :apply_to_bill) do
      {nil, opts} -> {:ok, payload, opts}
      {%VendorBill{} = bill, opts} -> apply_on_create(tenant, event, bill, payload, opts)
      _invalid -> {:error, :vendor_credit_bill_invalid}
    end
  end

  defp apply_on_create(
         %{id: tenant_id} = tenant,
         %{
           command_action: :create,
           mutation_context: %{group_kind: :ui, tenant_id: tenant_id} = context
         },
         %{id: id, tenant_id: tenant_id, currency: currency, vendor_id: vendor_id} = bill,
         %{
           "bill_id" => id,
           "vendor_id" => vendor_id,
           "currency" => currency,
           "applied_document_currency" => currency,
           "approval_status" => "approved"
         } = payload,
         opts
       )
       when is_binary(id) and is_binary(vendor_id) do
    # The credit's database ID does not exist yet. Its server-generated source
    # identity is deterministic across retries of the same command.
    with :post <- ApprovalSettings.submit_action(tenant, "finance.vendor_credit"),
         {:ok, amount} <- Currency.round(payload["total_amount"], currency),
         true <- Decimal.positive?(amount) and Decimal.equal?(amount, payload["total_amount"]),
         {:ok, desired} <-
           apply_application_change([], payload["source_id"], :apply, [
             %{"bill_id" => id, "amount" => CreditBalance.decimal_string(amount)}
           ]) do
      payload =
        payload |> CreditBalance.apply_allocations(desired) |> Map.put("status", "applied")

      opts = Keyword.put(opts, :expected_bill_updated_at, bill.updated_at)
      {:ok, payload, vendor_credit_application_opts(context, :create, payload, [], desired, opts)}
    else
      :submit -> {:error, :vendor_credit_approval_required}
      _invalid -> {:error, :vendor_credit_amount_invalid}
    end
  end

  defp apply_on_create(_, _, _, _, _), do: {:error, :vendor_credit_bill_invalid}

  def lifecycle_application_opts(
        _tenant,
        _vendor_credit,
        action,
        _route_action,
        _event_key,
        _payload,
        _mutation_context,
        opts
      )
      when action not in [:void, :delete],
      do: {:ok, opts}

  def lifecycle_application_opts(
        _tenant,
        vendor_credit,
        action,
        _route_action,
        event_key,
        payload,
        mutation_context,
        opts
      ) do
    with {:ok, base_applications, desired_applications} <-
           accepted_application_state(
             mutation_context,
             event_key,
             vendor_credit,
             action,
             nil
           ) do
      {:ok,
       vendor_credit_application_opts(
         mutation_context,
         action,
         payload,
         base_applications,
         desired_applications,
         opts
       )}
    end
  end

  def vendor_credit_application_opts(
        mutation_context,
        route_action,
        payload,
        base_applications,
        desired_applications,
        opts
      ) do
    companion =
      VendorCreditApplication.new(
        mutation_context,
        route_action,
        if(route_action == :create, do: :create, else: :update),
        payload,
        Keyword.merge(opts,
          base_applications: base_applications,
          desired_applications: desired_applications
        )
      )

    opts
    |> Keyword.drop([:vendor_credit_application_fault, :expected_bill_updated_at])
    |> Keyword.put(:atomic_companion, companion)
    |> Keyword.put(:atomic_companion_evidence, companion.source_evidence)
  end

  def accepted_application_state(context, event_key, vendor_credit, action, change) do
    case ResourcePropagation.accepted_actor_mutation(
           VendorCreditSpec,
           context.tenant_id,
           context,
           event_key
         ) do
      {_group,
       %CanonicalMutation{
         document_id: document_id,
         command: %{
           "application_evidence" => %{
             "state" => %{
               "allocations" => desired,
               "base_allocations" => base
             }
           }
         }
       }}
      when document_id == vendor_credit.id ->
        {:ok, base, desired}

      {_group, %CanonicalMutation{document_id: document_id}}
      when document_id != vendor_credit.id ->
        {:error, :resource_update_target_mismatch}

      {_group, %CanonicalMutation{}} ->
        {:error, :vendor_credit_application_evidence_missing}

      nil ->
        with {:ok, base} <- application_snapshot(context.tenant_id, vendor_credit.id),
             {:ok, desired} <- apply_application_change(base, vendor_credit.id, action, change) do
          {:ok, base, desired}
        end
    end
  end

  defp application_snapshot(tenant_id, vendor_credit_id) do
    applications =
      TenantContext.with(tenant_id, fn ->
        Repo.with_tenant(tenant_id, fn ->
          DocumentEdge
          |> where(
            [edge],
            edge.tenant_id == ^tenant_id and edge.source_document_id == ^vendor_credit_id and
              edge.edge_type == :settles and edge.target_document_type == "vendor_bill"
          )
          |> order_by([edge], asc: edge.target_document_id)
          |> Repo.all()
        end)
      end)
      |> Enum.filter(&active_application_edge?/1)
      |> Enum.reduce_while({:ok, []}, fn edge, {:ok, snapshots} ->
        case application_edge_snapshot(edge, vendor_credit_id) do
          {:ok, snapshot} -> {:cont, {:ok, [snapshot | snapshots]}}
          {:error, _reason} = error -> {:halt, error}
        end
      end)

    case applications do
      {:ok, snapshots} ->
        {:ok, Enum.sort_by(snapshots, &{&1["bill_id"], &1["allocation_id"]})}

      {:error, _reason} = error ->
        error
    end
  end

  defp application_edge_snapshot(edge, vendor_credit_id) do
    case Decimal.cast(get_in(edge.metadata || %{}, ["amount"])) do
      {:ok, amount} ->
        if Decimal.compare(amount, 0) == :gt do
          {:ok,
           %{
             "allocated_at" => get_in(edge.metadata || %{}, ["allocated_at"]),
             "allocation_id" =>
               get_in(edge.metadata || %{}, ["allocation_id"]) ||
                 VendorCreditApplication.allocation_id(
                   vendor_credit_id,
                   edge.target_document_id
                 ),
             "amount" => CreditBalance.decimal_string(amount),
             "bill_id" => edge.target_document_id
           }}
        else
          {:error, :vendor_credit_settlement_edge_amount_invalid}
        end

      _invalid ->
        {:error, :vendor_credit_settlement_edge_amount_invalid}
    end
  end

  defp active_application_edge?(edge),
    do: get_in(edge.metadata || %{}, ["application_status"]) != "withdrawn"

  def normalized_application_change(:apply, allocations) when is_map(allocations) do
    allocations
    |> Enum.reduce_while({:ok, []}, fn {bill_id, amount}, {:ok, normalized} ->
      with {:ok, bill_id} <- cast_uuid(bill_id, :vendor_credit_bill_id_invalid),
           {:ok, amount} <- CreditBalance.positive_allocation(amount) do
        {:cont,
         {:ok,
          [
            %{"amount" => CreditBalance.decimal_string(amount), "bill_id" => bill_id}
            | normalized
          ]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.sort_by(normalized, & &1["bill_id"])}
      {:error, _reason} = error -> error
    end
  end

  def normalized_application_change(:unapply, bill_id) do
    with {:ok, bill_id} <- cast_uuid(bill_id, :vendor_credit_bill_id_invalid) do
      {:ok, %{"bill_id" => bill_id}}
    end
  end

  defp apply_application_change(base, vendor_credit_id, :apply, changes) do
    desired = Map.new(base, &{&1["bill_id"], &1})

    desired =
      Enum.reduce(changes, desired, fn change, acc ->
        bill_id = change["bill_id"]

        application = %{
          "allocated_at" => Map.get(acc[bill_id] || %{}, "allocated_at"),
          "allocation_id" => VendorCreditApplication.allocation_id(vendor_credit_id, bill_id),
          "amount" => change["amount"],
          "bill_id" => bill_id
        }

        Map.put(acc, bill_id, application)
      end)

    {:ok, desired |> Map.values() |> Enum.sort_by(& &1["bill_id"])}
  end

  defp apply_application_change(base, _vendor_credit_id, :unapply, %{
         "bill_id" => bill_id
       }) do
    if Enum.any?(base, &(&1["bill_id"] == bill_id)) do
      {:ok, Enum.reject(base, &(&1["bill_id"] == bill_id))}
    else
      {:error, :vendor_credit_application_missing}
    end
  end

  defp apply_application_change(_base, _vendor_credit_id, action, _change)
       when action in [:void, :delete],
       do: {:ok, []}

  defp cast_uuid(value, reason) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, reason}
    end
  end
end
