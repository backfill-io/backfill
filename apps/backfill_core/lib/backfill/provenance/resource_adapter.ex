# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.ResourceAdapter do
  @moduledoc """
  Resource-specific persistence seam for the shared occurrence writer.

  An adapter owns document lookup, Ash actions, effective payload projection,
  canonical version/line persistence, operation mapping, and policy dispatch.
  The writer owns the transaction and occurrence protocol.
  """

  alias Backfill.Resources.CanonicalVersion

  @type notifications :: [Ash.Notifier.Notification.t()]

  @callback resource() :: module()
  @callback document_type() :: String.t()
  @callback normalize_canonical(term()) :: term()
  @callback locate_document(Ecto.UUID.t(), map()) :: struct() | nil

  @doc """
  Fetches a document within the tenant and authority of the enclosing provenance command.
  A missing record returns nil. Other read failures abort the command.
  """
  @callback get_document(Ecto.UUID.t(), Ecto.UUID.t()) :: struct() | nil

  @callback prepare_dependencies(map(), keyword()) ::
              {:ok, term()} | {:legacy_unsupported, String.t()} | {:error, term()}

  @callback effective_dependencies(struct(), term()) :: {:ok, map() | nil} | {:error, term()}

  @callback rejected_dependencies(term(), String.t()) :: map() | nil

  @callback create_document(map(), term(), map(), keyword()) ::
              {:ok, struct(), notifications()} | {:error, term()}

  @callback update_document(map(), struct(), term(), map(), keyword()) ::
              {:ok, struct(), notifications()} | {:error, term()}

  @callback semantic_action(map(), struct(), atom(), term(), map(), keyword()) ::
              {:ok, struct(), notifications()} | {:error, term()}

  @callback effective_payload(map(), struct()) :: map()

  @callback persist_version(%{
              required(:tenant) => map(),
              required(:document) => struct(),
              required(:parent) => CanonicalVersion.t() | nil,
              required(:canonical) => term(),
              required(:payload) => map(),
              required(:content_hash) => String.t(),
              required(:content_hash_version) => pos_integer(),
              required(:mutation_id) => Ecto.UUID.t(),
              required(:version_id) => Ecto.UUID.t(),
              required(:semantic_action) => atom() | nil,
              required(:opts) => keyword()
            }) :: {:ok, CanonicalVersion.t()} | {:error, term()}

  @callback persist_lines(map(), struct(), CanonicalVersion.t(), term(), keyword()) ::
              {:ok, term()} | {:error, term()}

  @callback operation(map(), CanonicalVersion.t() | nil) :: atom()

  @callback enqueue_policies(CanonicalVersion.t(), Ecto.UUID.t(), keyword()) ::
              {:ok, CanonicalVersion.t()} | {:error, term()}
end
