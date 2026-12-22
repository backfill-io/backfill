# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.OpenAPI.Summary do
  @moduledoc false

  alias Backfill.OpenAPI.Records

  @date %{"type" => "string", "format" => "date"}
  @currency %{"type" => "string", "pattern" => "^[A-Z]{3}$"}
  @decimal %{"type" => "string", "pattern" => "^-?[0-9]+(?:[.][0-9]+)?$"}
  @boolean %{"type" => "boolean"}
  @page %{"type" => "integer", "minimum" => 1}
  @limit Map.put(@page, "maximum", 200)
  @period %{"start_date" => @date, "end_date" => @date}
  @reports ~w(income_statement cash_flow balance_sheet trial_balance)
  @activity ~w(invoices payments bank journals)

  def access do
    flags = ~w(summary_reports activity submit_proposals finance_read report_read)

    record(%{
      "object" => enum(["access"]),
      "schema_version" => %{"type" => "integer", "enum" => [1]},
      "profile" => enum(~w(legacy private_agent detailed_agent submission operator)),
      "capabilities" => record(Map.new(flags, &{&1, @boolean}))
    })
    |> update_in(
      ["properties"],
      &Map.merge(&1, %{
        "functional_currency" => @currency,
        "invoice_approval_required" => @boolean
      })
    )
  end

  def routes do
    reports =
      for name <- @reports do
        params = dates(name) ++ [query("method", enum(["accrual"]))]

        {"/v1/summary/reports/" <> name, "get" <> Macro.camelize(name) <> "Summary",
         "Summarize " <> String.replace(name, "_", " "), "reports:summary", params, report(name)}
      end

    activity =
      for name <- @activity do
        params =
          dates(name) ++ [query("page", @page), query("limit", Map.put(@limit, "default", 50))]

        {"/v1/summary/activity/" <> name, "list" <> Macro.camelize(name) <> "Summary",
         "List reduced activity for " <> name, "finance:activity", params, activity(name)}
      end

    reports ++ activity
  end

  defp dates(name) when name in ~w(trial_balance balance_sheet),
    do: [query("as_of_date", @date, true)]

  defp dates(_), do: [query("start_date", @date, true), query("end_date", @date, true)]

  defp report(name) do
    period =
      case name do
        "trial_balance" -> %{"as_of_date" => @date}
        "balance_sheet" -> %{"as_of_date" => @date, "accounting_method" => enum(["accrual"])}
        _ -> Map.put(@period, "accounting_method", enum(["accrual"]))
      end

    period
    |> Map.merge(%{
      "object" => enum(["report_summary"]),
      "report_type" => enum([name]),
      "functional_currency" => @currency,
      "metrics" => record(metrics(name))
    })
    |> record()
  end

  defp metrics("income_statement") do
    amounts(~w(income cogs gross_profit expenses net_operating_income other_income
               other_expenses net_other_income net_income))
  end

  defp metrics("cash_flow") do
    amounts(~w(net_income operating investing financing net_change_in_cash beginning_cash
               ending_cash actual_change_in_cash reconciliation_difference))
    |> Map.put("reconciled", @boolean)
  end

  defp metrics("balance_sheet") do
    amounts(~w(total_assets total_liabilities total_equity)) |> Map.put("balanced", @boolean)
  end

  defp metrics("trial_balance"), do: Map.put(amounts(~w(debits credits)), "balanced", @boolean)

  defp activity(name) do
    details =
      case name do
        "bank" -> %{"status" => enum(["pending"])}
        "payments" -> %{"through_inclusive" => %{"type" => "string", "format" => "date-time"}}
        _ -> %{}
      end

    @period
    |> Map.merge(details)
    |> Map.merge(%{
      "object" => enum(["list"]),
      "resource" => enum([name]),
      "pagination" =>
        record(%{
          "page" => @page,
          "limit" => @limit,
          "total_count" => %{"type" => "integer", "minimum" => 0},
          "has_more" => @boolean
        }),
      "data" => %{"type" => "array", "items" => row(name)}
    })
    |> record()
  end

  defp row("journals") do
    base = %{
      "row" => @page,
      "date" => @date,
      "status" => enum(~w(draft posted pending_reversal reversed superseded deleted))
    }

    %{
      "oneOf" => [
        record(Map.put(base, "available", %{"type" => "boolean", "enum" => [false]})),
        record(
          Map.merge(base, %{
            "available" => %{"type" => "boolean", "enum" => [true]},
            "functional_currency" => @currency,
            "debits" => @decimal,
            "credits" => @decimal
          })
        )
      ]
    }
  end

  defp row(name) do
    statuses =
      case name do
        "bank" ->
          %{"status" => enum(["pending"])}

        "payments" ->
          %{"status" => enum(~w(pending completed failed refunded void))}

        "invoices" ->
          %{
            "approval_status" => enum(~w(draft pending_approval approved rejected void)),
            "payment_status" => %{
              "type" => ["string", "null"],
              "enum" => [nil | ~w(unpaid partially_paid paid uncollectible)]
            }
          }
      end

    statuses
    |> Map.merge(%{
      "row" => @page,
      "date" => @date,
      "amount" => @decimal,
      "currency" => @currency
    })
    |> record()
  end

  defp amounts(names), do: Map.new(names, &{&1, @decimal})
  defp enum(values), do: %{"type" => "string", "enum" => values}
  defp record(fields), do: Map.put(Records.record(fields), "additionalProperties", false)

  defp query(name, schema, required \\ false) do
    %{"in" => "query", "name" => name, "required" => required, "schema" => schema}
  end
end
