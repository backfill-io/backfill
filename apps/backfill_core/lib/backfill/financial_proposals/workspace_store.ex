# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.Workspace.Store do
  @moduledoc false

  import Ecto.Query
  alias Backfill.Accounts.User
  alias Backfill.{FinancialProposals, Repo}
  alias Backfill.FinancialProposals.ReviewAccess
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

  # Account deletion locks this row FOR UPDATE before scanning private records.
  # An operator request can have passed its membership check just before that.
  def lock_owner(actor) do
    owner =
      Repo.one(
        from(u in User, where: u.id == ^actor.user.id, select: u.id, lock: "FOR KEY SHARE")
      )

    if is_nil(owner), do: {:error, :forbidden}, else: :ok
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
    kinds = Enum.filter([:invoice_import, :payment], &ReviewAccess.allowed?(actor, &1))
    batches = from(b in Batch, where: b.tenant_id == ^actor.tenant.id)

    # Both submitted kinds need the same grant, so one check covers each person.
    owners =
      from(b in batches, distinct: true, select: b.owner_id)
      |> Repo.all()
      |> Enum.filter(&FinancialProposals.reviewer?(actor.tenant.id, &1, :invoice_import))

    Repo.all(
      from(p in Proposal,
        as: :item,
        where: p.tenant_id == ^actor.tenant.id and p.origin == :api and p.status == :draft,
        where: p.kind in ^kinds,
        where:
          not exists(
            from(b in batches,
              where: b.owner_id in ^owners and parent_as(:item).id in b.item_ids
            )
          ),
        order_by: [asc: p.inserted_at, asc: p.id]
      )
    )
  end

  defp claims(actor, id) do
    from(b in Batch, where: b.tenant_id == ^actor.tenant.id and ^id in b.item_ids)
  end

  # Check a whole Inbox selection in one query, with one permission check
  # per distinct owner and proposal kind, even for a large batch.
  def claimed?(actor, ids) do
    from(b in Batch,
      join: p in Proposal,
      on: p.tenant_id == b.tenant_id and p.id in b.item_ids,
      where: b.tenant_id == ^actor.tenant.id and p.id in ^ids,
      distinct: true,
      select: {b.owner_id, p.kind}
    )
    |> Repo.all()
    |> Enum.any?(fn {owner, kind} ->
      FinancialProposals.reviewer?(actor.tenant.id, owner, kind)
    end)
  end

  # Inclusion holds the proposal lock until the new batch is saved. Another
  # reviewer may hold their batch lock and be waiting for this same proposal.
  # Refuse the transfer if any batch is busy, avoiding a lock-order inversion.
  def take_claim(actor, %{id: id, kind: kind}) do
    query = claims(actor, id)
    previous = Repo.all(from(b in query, lock: "FOR UPDATE SKIP LOCKED"))

    if length(previous) == Repo.aggregate(query, :count) and
         not Enum.any?(
           previous,
           &FinancialProposals.reviewer?(actor.tenant.id, &1.owner_id, kind)
         ) do
      Enum.each(previous, &release(&1, id))
    else
      {:error, :claimed}
    end
  end

  defp release(batch, id) do
    save(batch,
      item_ids: List.delete(batch.item_ids, id),
      revision: batch.revision + 1,
      outcomes: Map.delete(batch.outcomes, id),
      preview: nil,
      execution_id: remaining_execution(batch, id)
    )
  end

  # Retire an interrupted decision covering the transferred draft. Its
  # receipts stay on the original request and committed items stay in place.
  defp remaining_execution(%Batch{execution_id: nil}, _), do: nil

  defp remaining_execution(batch, id) do
    order =
      Repo.one(
        from(r in Request,
          where: r.tenant_id == ^batch.tenant_id and r.owner_id == ^batch.owner_id,
          where: r.batch_id == ^batch.id and r.id == ^batch.execution_id,
          select: r.approval["order"]
        )
      )

    if is_list(order) and id not in order, do: batch.execution_id
  end

  def editable_item?(actor, id) do
    Repo.exists?(
      from(b in own(Batch, actor), where: ^id in b.item_ids and is_nil(b.execution_id))
    )
  end

  # Only the owner's next uncommitted item in an approved execution can use
  # the workspace path. The batch and proposal are locked by Workspace.step.
  def executing_item?(actor, id) do
    query =
      from(b in own(Batch, actor),
        join: r in Request,
        on:
          r.id == b.execution_id and r.batch_id == b.id and r.tenant_id == b.tenant_id and
            r.owner_id == b.owner_id,
        where: ^id in b.item_ids and r.operation == "execute",
        select: {r.approval, r.receipts}
      )

    case Repo.one(query) do
      {%{"order" => order}, receipts} ->
        Enum.find(order, &(not Map.has_key?(receipts, &1))) == id

      _ ->
        false
    end
  end

  def save(row, changes), do: row |> Ecto.Changeset.change(changes) |> Repo.update!()

  def new(actor, title),
    do: Repo.insert!(%Batch{owner_id: actor.user.id, tenant_id: actor.tenant.id, title: title})

  def request(actor, id), do: Repo.one!(from(r in own(Request, actor), where: r.id == ^id))

  @doc "Follow a key that resumed an earlier execution back to its frozen decision."
  def original(actor, %Request{approval: %{"resumes" => id}}), do: request(actor, id)
  def original(_, request), do: request

  # Keep only hashes of keys and input. Replays resolve the current state,
  # including any later per-item receipts, after authorization.
  def once(actor, operation, id, params, key, action)
      when is_binary(key) and byte_size(key) in 1..255 do
    if Regex.match?(~r/[^!-~]/, key) do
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
