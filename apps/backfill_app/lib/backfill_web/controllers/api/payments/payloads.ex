# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Payments.Payloads do
  @moduledoc false

  alias Backfill.Domains.Document
  alias Backfill.Finance.CashList

  defdelegate fetch_latest_payloads(payments, tenant_id, actor),
    to: CashList,
    as: :latest_payment_payloads

  def fetch_latest_payload(payment_id, tenant_id, actor) do
    case Document.get_latest_document_version(payment_id, actor: actor, tenant: tenant_id) do
      {:ok, nil} -> %{}
      {:ok, version} -> version.payload || %{}
      {:error, _} -> %{}
    end
  end
end
