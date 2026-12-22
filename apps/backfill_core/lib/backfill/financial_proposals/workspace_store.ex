# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Workspace.Store do
  @moduledoc false

  import Ecto.Query
  alias Backfill.{FinancialProposals, Repo}
  alias Backfill.Resources.Finance.Proposal

  defmodule Batch do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:id, :binary_id, autogenerate: true}
    schema "proposal_batches" do
      field(:tenant_id, :binary_id)
      field(:owner_id, :binary_id)
      field(:title, :string)
      field(:revision, :integer, default: 1)
      field(:item_ids, {:array, :binary_id}, default: [])
      field(:preview, :map)
      field(:execution_id, :binary_id)
      field(:outcomes, :map, default: %{})
      timestamps(type: :utc_datetime_usec)
    end
  end

  defmodule Request do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:id, :binary_id, autogenerate: true}
    schema "proposal_batch_requests" do
      field(:tenant_id, :binary_id)
      field(:owner_id, :binary_id)
      field(:batch_id, :binary_id)
      field(:operation, :string)
      field(:key_hash, :string)
      field(:request_hash, :string)
      field(:approval, :map)
      field(:receipts, :map, default: %{})
      timestamps(type: :utc_datetime_usec)
    end
  end

  defp own(table, actor) do
    from(b in table, where: b.tenant_id == ^actor.tenant.id and b.owner_id == ^actor.user.id)
  end

  def list(actor),
    do: Repo.all(from(b in own(Batch, actor), order_by: [desc: b.updated_at, asc: b.id]))

  def batch(actor, id, lock? \\ false) do
    query = from(b in own(Batch, actor), where: b.id == ^id)

    case uuid?(id) && Repo.one(if lock?, do: from(b in query, lock: "FOR UPDATE"), else: query) do
      %Batch{} = batch -> {:ok, batch}
      _ -> {:error, :not_found}
    end
  end

  def items(actor, ids, lock? \\ false) do
    query =
      from(p in Proposal,
        where: p.tenant_id == ^actor.tenant.id and p.id in ^ids,
        where: p.origin == :api or (p.origin == :operator and p.proposed_by_id == ^actor.user.id),
        order_by: p.id
      )

    rows = Repo.all(if lock?, do: from(p in query, lock: "FOR UPDATE"), else: query)

    if length(rows) == length(ids) do
      by_id = Map.new(rows, &{&1.id, &1})
      {:ok, Enum.map(ids, &Map.fetch!(by_id, &1))}
    else
      {:error, :not_found}
    end
  end

  def inbox(actor) do
    Repo.all(
      from(p in Proposal,
        as: :item,
        where: p.tenant_id == ^actor.tenant.id and p.origin == :api and p.status == :draft,
        where: not exists(from(b in own(Batch, actor), where: parent_as(:item).id in b.item_ids)),
        order_by: [asc: p.inserted_at, asc: p.id]
      )
    )
  end

  def save(row, changes), do: row |> Ecto.Changeset.change(changes) |> Repo.update!()

  def new(actor, title),
    do: Repo.insert!(%Batch{owner_id: actor.user.id, tenant_id: actor.tenant.id, title: title})

  def request(actor, id), do: Repo.one!(from(r in own(Request, actor), where: r.id == ^id))

  # Keep only hashes of keys and input. Replays resolve the current state,
  # including any later per-item receipts, after authorization.
  def once(actor, operation, id, params, key, action)
      when is_binary(key) and byte_size(key) in 1..255 do
    if String.trim(key) == "" do
      {:error, :idempotency_key_required}
    else
      hash = FinancialProposals.digest({operation, id, params})
      key_hash = FinancialProposals.digest(key)
      :ok = Repo.advisory_xact_lock(actor.tenant.id, "operator:" <> key_hash)

      case Repo.one(from(r in own(Request, actor), where: r.key_hash == ^key_hash)) do
        nil ->
          request = %Request{
            id: Ecto.UUID.generate(),
            owner_id: actor.user.id,
            tenant_id: actor.tenant.id,
            operation: operation,
            request_hash: hash,
            key_hash: key_hash
          }

          persist(request, action)

        %Request{request_hash: ^hash} = request ->
          {:ok, request}

        _ ->
          {:error, :idempotency_conflict}
      end
    end
  end

  def once(_, _, _, _, _, _), do: {:error, :idempotency_key_required}

  defp persist(request, action) do
    with {:ok, batch, approval} <- action.(request.id) do
      {:ok, Repo.insert!(%{request | batch_id: batch.id, approval: approval})}
    end
  end

  def uuid?(<<_::binary-size(36)>> = id), do: Ecto.UUID.cast(id) == {:ok, id}
  def uuid?(_), do: false
end
