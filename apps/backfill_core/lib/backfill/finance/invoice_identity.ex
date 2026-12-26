# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.InvoiceIdentity do
  @moduledoc """
  Serializes invoice numbers across proposal imports and restricted API creates.
  The caller holds the transaction through invoice creation. API creates also
  reserve their source identity, even when they supply a different number.
  """

  import Ecto.Query

  alias Backfill.Repo
  alias Backfill.Resources.Finance.Invoice

  def check_available(tenant_id, number, source_id \\ nil) do
    number = String.trim(number)
    :ok = Repo.advisory_xact_lock(tenant_id, "invoice-import:" <> String.downcase(number))

    duplicate =
      dynamic(
        [i],
        fragment("lower(btrim(?)) = lower(?)", i.document_number, ^number) or
          fragment("lower(btrim(?->>'document_number')) = lower(?)", i.metadata, ^number)
      )

    duplicate =
      if source_id,
        do: dynamic([i], ^duplicate or i.source_id == ^source_id),
        else: duplicate

    query = from(i in Invoice, where: i.tenant_id == ^tenant_id, where: ^duplicate)
    if Repo.exists?(query), do: {:error, :duplicate_invoice}, else: :ok
  end
end
