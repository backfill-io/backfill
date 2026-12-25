# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Accounts.OperatorSession do
  @moduledoc """
  Short-lived human credentials for proposal review in one company.

  The opaque token has no browser or API-client authority. Only its digest is
  stored, alongside the membership and MFA state at login. Using UserToken
  makes native password recovery and account-wide logout revoke it as well.
  """

  import Ecto.Query

  alias Backfill.{Accounts, Actor, FinancialProposals, Repo, TenantContext}
  alias Backfill.Accounts.{TOTP, User, UserToken}
  alias Backfill.FinancialProposals.ReviewAccess

  @purpose "operator:proposals:"
  @minutes 15

  def create(
        %{"email" => email, "password" => password, "tenant_id" => tenant} = params,
        limit_mfa
      )
      when is_binary(email) and is_binary(password) and is_binary(tenant) and
             byte_size(tenant) == 36 do
    # Browser login accepts pending invitations. This flow must never change
    # membership or silently choose a different company.
    with true <- Map.drop(params, ~w(email password tenant_id code)) == %{},
         true <- valid_code?(params),
         {:ok, tenant_id} <- Ecto.UUID.cast(tenant),
         false <- String.contains?(email, <<0>>),
         user = Accounts.get_user_by_email(String.trim(email)),
         true <- User.valid_password?(user, password) do
      Repo.transact(fn ->
        issue(user, tenant_id, params["code"], limit_mfa)
      end)
    else
      _ -> {:error, :unauthorized}
    end
  end

  def create(_, _), do: {:error, :unauthorized}

  defp valid_code?(%{"code" => code}),
    do: is_binary(code) and Regex.match?(~r/\A[0-9]{6}\z/, code)

  defp valid_code?(_), do: true

  # Keep bcrypt outside the transaction, then serialize issuance with password
  # resets and MFA changes. No password or password digest is used as a SQL filter.
  defp issue(previous, tenant_id, code, limit_mfa) do
    user = Repo.one(from(u in User, where: u.id == ^previous.id, lock: "FOR UPDATE"))

    with %User{deactivated_at: nil, confirmed_at: confirmed} when not is_nil(confirmed) <- user,
         true <- user.hashed_password == previous.hashed_password and user.email == previous.email,
         :ok <- verify_mfa(user, code, limit_mfa),
         {:ok, actor} <- current_actor(user.id, tenant_id) do
      save(actor)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unauthorized}
    end
  end

  defp verify_mfa(%User{totp_enabled: false}, _, _), do: :ok
  defp verify_mfa(_, nil, _), do: {:error, :mfa_required}

  defp verify_mfa(user, code, limit_mfa) do
    with :ok <- limit_mfa.(user.id),
         {:ok, _} <- TOTP.verify(user, code) do
      :ok
    else
      {:error, :rate_limited} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  defp save(actor) do
    token = "bfo_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    now = DateTime.utc_now(:second)
    cutoff = DateTime.add(now, -@minutes, :minute)

    Repo.delete_all(
      from(t in sessions(), where: t.user_id == ^actor.user.id and t.inserted_at <= ^cutoff)
    )

    Repo.insert!(%UserToken{
      user_id: actor.user.id,
      context: context(actor),
      token: digest(token),
      inserted_at: now
    })

    {:ok,
     %{
       token: token,
       user_id: actor.user.id,
       tenant_id: actor.tenant.id,
       expires_at: DateTime.add(now, @minutes, :minute)
     }}
  end

  @doc "Reload the human and their exact, still-authorized membership on each request."
  def authenticate(token) do
    cutoff = DateTime.add(DateTime.utc_now(:second), -@minutes, :minute)

    with {:ok, query} <- lookup(token),
         %UserToken{context: @purpose <> <<tenant_id::binary-size(36)>> <> ":" <> _} = session <-
           Repo.one(from(t in query, where: t.inserted_at > ^cutoff)),
         {:ok, actor} <- current_actor(session.user_id, tenant_id),
         true <- context(actor) == session.context do
      {:ok, actor}
    else
      {:error, :forbidden} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  @doc "Allow logout even after a user loses access to the company."
  def revoke(token) do
    with {:ok, query} <- lookup(token) do
      Repo.delete_all(query)
      :ok
    end
  end

  @doc "Revoke review sessions under the same user lock as the MFA change and sign-in."
  def revoke_on_mfa_change(%User{id: id} = previous, %User{id: id} = updated) do
    # Device rotation can return totp_enabled to its previous value. Advancing
    # the replay counter during normal verification should preserve sessions.
    if previous.totp_enabled != updated.totp_enabled do
      Repo.delete_all(from(t in sessions(), where: t.user_id == ^id))
    end

    :ok
  end

  defp current_actor(user_id, tenant_id) do
    TenantContext.with(tenant_id, fn ->
      previous = Actor.new(%{id: user_id}, %{id: tenant_id}, nil)

      with {:ok, actor} <- FinancialProposals.refresh_actor(previous),
           true <- not is_nil(actor.user.confirmed_at),
           :ok <- ReviewAccess.session(actor) do
        {:ok, actor}
      else
        _ -> {:error, :forbidden}
      end
    end)
  end

  defp context(actor) do
    @purpose <> "#{actor.tenant.id}:#{actor.tenant_user.id}:#{actor.user.totp_enabled}"
  end

  defp lookup("bfo_" <> encoded = token) when byte_size(encoded) == 43 do
    if Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, encoded),
      do: {:ok, from(t in sessions(), where: t.token == ^digest(token))},
      else: {:error, :unauthorized}
  end

  defp lookup(_), do: {:error, :unauthorized}
  defp sessions, do: from(t in UserToken, where: like(t.context, ^(@purpose <> "%")))
  defp digest(token), do: :crypto.hash(:sha256, token)
end
