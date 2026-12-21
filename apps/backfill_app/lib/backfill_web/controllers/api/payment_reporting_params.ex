# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.PaymentReportingParams do
  @moduledoc "Payment method and 1099 choices shared by expenses and bill payments."

  # The canonical type takes precedence over the method when both are present.
  # Let the workflow rederive it if the client replaces only the method.
  def reset_method_type(payload, %{"payment_method" => method})
      when method not in [nil, ""] do
    if payload["payment_method"] != method do
      Map.delete(payload, "payment_method_type")
    else
      payload
    end
  end

  def reset_method_type(payload, _params), do: payload

  # Keep the optional response flag absent for inherited eligibility. Echoing
  # the database default of false back to PUT would create an explicit opt-out.
  def project_1099(%{"form_1099_type" => "excluded"} = data),
    do: Map.put(data, "is_1099_eligible", false)

  def project_1099(%{"is_1099_eligible" => true} = data), do: data
  def project_1099(data), do: Map.delete(data, "is_1099_eligible")

  # An omitted flag inherits the vendor setting. Persist an explicit opt-out
  # separately because the underlying boolean also defaults to false.
  def normalize_1099(payload, %{"is_1099_eligible" => flag})
      when flag in [false, "false", 0, "0"] do
    Map.put(payload, "form_1099_type", "excluded")
  end

  def normalize_1099(%{"form_1099_type" => "excluded"} = payload, %{"is_1099_eligible" => flag})
      when flag in [true, "true", 1, "1"] do
    Map.delete(payload, "form_1099_type")
  end

  def normalize_1099(payload, %{"form_1099_type" => "excluded"}),
    do: Map.put(payload, "is_1099_eligible", false)

  def normalize_1099(payload, _params), do: payload
end
