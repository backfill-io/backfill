# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.Tools do
  @moduledoc "Actor-scoped reads, review edits and draft proposals. No model posting tool."
  alias Backfill.Assistant
  alias Backfill.Assistant.{BankFeed, Commands, FinanceInbox}
  alias Backfill.Domains.{Finance, Ledger}

  @string %{type: "string"}
  @category_types %{type: "string", enum: ["expense", "deposit", "transfer_out", "transfer_in"]}
  @decimal %{type: "string", pattern: "^-?[0-9]+(\\.[0-9]+)?$"}
  @line %{
    type: "object",
    additionalProperties: false,
    properties: %{
      account_id: @string,
      debit_amount: @string,
      credit_amount: @string,
      description: @string
    },
    required: ["account_id", "debit_amount", "credit_amount"]
  }

  def definitions do
    [
      tool(
        "list_inbox_items",
        "List Finance Inbox work: uploaded documents, bank transactions needing attention, proposals to approve (category drafts), and errors. For an account's pending transactions use list_bank_transactions. An open inbox item can represent a pending bank transaction.",
        %{
          category: %{
            type: "string",
            enum: ["all", "documents", "transactions", "drafts", "errors"]
          },
          status: %{type: "string", enum: ["open", "resolved", "dismissed", "all"]},
          query: @string
        },
        []
      ),
      tool(
        "view_inbox_item",
        "Read one Finance Inbox item by id: a document's extracted fields with saved corrections applied, a bank transaction, a draft journal entry or payment, or an error. Set include_document to also read the uploaded file when you need to check values against the source.",
        %{id: @string, include_document: %{type: "boolean"}},
        ["id"]
      ),
      tool(
        "find_items",
        "Search active products and services by name, SKU, or description; leave query empty to list them. UUIDs are authoritative.",
        %{query: @string},
        []
      ),
      tool(
        "update_invoice_extraction",
        "Correct an invoice document awaiting review in the Finance Inbox. Send only fields that should change. lines replaces every line, so include each line to keep, in order, with its description. A line's item_id from find_items applies that product or service and its income account. Amounts are quantity × rate. Saves the review only; the user creates the invoice from the inbox.",
        %{
          task_id: @string,
          customer_id: @string,
          invoice_number: %{type: "string", maxLength: 100},
          invoice_date: @string,
          due_date: @string,
          terms: %{type: "string", enum: ["due_on_receipt", "net_15", "net_30", "net_60"]},
          currency: @string,
          notes: %{type: "string", maxLength: 4000},
          lines: %{
            type: "array",
            minItems: 1,
            maxItems: 100,
            items: %{
              type: "object",
              additionalProperties: false,
              properties: %{
                item_id: @string,
                description: %{type: "string", maxLength: 1000},
                quantity: @decimal,
                rate: @decimal,
                account_id: @string
              },
              required: ["quantity", "rate"]
            }
          }
        },
        ["task_id"]
      ),
      tool(
        "find_invoices",
        "Find recent invoices; query matches customer or invoice number. User can pick a returned invoice.",
        %{query: @string},
        []
      ),
      tool("find_customers", "Resolve a customer name to a UUID.", %{query: @string}, ["query"]),
      tool(
        "find_payments",
        "Check recent payments for a customer before proposing a receipt.",
        %{customer_id: @string},
        ["customer_id"]
      ),
      tool(
        "find_accounts",
        "Search all chart of accounts names; UUIDs are authoritative.",
        %{query: @string},
        ["query"]
      ),
      tool(
        "find_bank_accounts",
        "Find bank feed accounts by name, institution or last four digits. Use the matching id as bank_account_id for list_bank_transactions. Clarify ambiguous matches.",
        %{query: @string},
        []
      ),
      tool(
        "list_bank_transactions",
        "Read a page from the specified bank account's register. Defaults to all pending rows, including rows outside the Finance Inbox and rows that already have categories. Continue with next_cursor until it is null.",
        %{
          bank_account_id: @string,
          status: %{type: "string", enum: ["pending", "posted", "reconciled", "excluded", "all"]},
          cursor: @string
        },
        ["bank_account_id"]
      ),
      tool(
        "categorize_bank_transactions",
        "Save categories immediately on pending, unassigned transactions. Include only rows the user asked to categorize. Use IDs and exact updated_at values from the selected transaction or list_bank_transactions, and an active chart account for each category. Report the per-row results. Transactions remain pending for separate posting.",
        %{
          bank_account_id: @string,
          transactions: %{
            type: "array",
            minItems: 1,
            maxItems: 25,
            items: %{
              type: "object",
              additionalProperties: false,
              properties: %{
                transaction_id: @string,
                updated_at: @string,
                account_id: @string,
                transaction_type: @category_types
              },
              required: ["transaction_id", "updated_at", "account_id", "transaction_type"]
            }
          }
        },
        ["bank_account_id", "transactions"]
      ),
      tool(
        "suggest_category",
        "Show a category suggestion for the selected pending transaction. For expenses use an expense-type account, not the bank or credit-card funding account. For deposits use a revenue-type account. Transfers use bank or credit-card accounts. The account_id must match the category you recommend in your response. Does not change or post it.",
        %{
          transaction_id: @string,
          account_id: @string,
          transaction_type: @category_types,
          reason: @string
        },
        ["transaction_id", "account_id", "transaction_type", "reason"]
      ),
      tool(
        "draft_journal_entry",
        "Save a balanced journal entry proposal in the Finance Inbox. Ask questions first when facts are missing. Never posts.",
        %{
          entry_date: @string,
          currency: @string,
          memo: @string,
          lines: %{type: "array", minItems: 2, maxItems: 100, items: @line}
        },
        ["entry_date", "currency", "memo", "lines"]
      ),
      tool(
        "draft_invoice",
        "Save a draft invoice. Confirm the customer and explicit tax amounts; no email is sent.",
        %{
          customer_id: @string,
          currency: @string,
          document_date: @string,
          due_date: @string,
          memo: @string,
          lines: %{
            type: "array",
            minItems: 1,
            maxItems: 100,
            items: %{
              type: "object",
              additionalProperties: false,
              properties: %{
                description: @string,
                account_id: @string,
                quantity: @string,
                unit_price: @string,
                tax_amount: @string
              },
              required: ["description", "account_id", "quantity", "unit_price", "tax_amount"]
            }
          }
        },
        ["customer_id", "currency", "document_date", "due_date", "lines"]
      ),
      tool(
        "prepare_payment",
        "Save a payment proposal in the Finance Inbox Proposals tab and show a review card in chat. Check existing payments first. User confirmation is required to record it.",
        %{
          invoice_id: @string,
          amount: @string,
          currency: @string,
          payment_date: @string,
          deposit_account_id: @string,
          reference: @string
        },
        ["invoice_id", "amount", "currency", "payment_date", "deposit_account_id"]
      )
    ]
  end

  def execute(name, input, actor, turn, selection) do
    definition = Enum.find(definitions(), &(&1.name == name))

    with true <- not is_nil(definition),
         schema <-
           definition.input_schema
           |> Jason.encode!()
           |> Jason.decode!()
           |> ExJsonSchema.Schema.resolve(),
         :ok <- ExJsonSchema.Validator.validate(schema, input),
         {:ok, actor} <- Assistant.enabled_actor(actor) do
      run(name, input, actor, turn, selection)
    else
      _ -> {:error, "Tool input or access is invalid. Ask for the missing details."}
    end
  end

  defp run("list_inbox_items", input, actor, _turn, _selection),
    do: FinanceInbox.list(actor, input)

  defp run("view_inbox_item", input, actor, _turn, _selection),
    do: FinanceInbox.view(actor, input["id"], input["include_document"] == true)

  defp run("find_bank_accounts", input, actor, _turn, _selection),
    do: BankFeed.find_accounts(actor, input)

  defp run("list_bank_transactions", input, actor, _turn, _selection),
    do: BankFeed.list_transactions(actor, input)

  defp run("find_items", input, actor, _turn, _selection) do
    with {:ok, items} <- Finance.list_canonical_items(Assistant.opts(actor)) do
      query = String.downcase(input["query"] || "")

      {:ok,
       %{
         items:
           items
           |> Enum.filter(fn item ->
             item.active and
               String.contains?(
                 String.downcase("#{item.name} #{item.sku} #{item.description}"),
                 query
               )
           end)
           |> Enum.sort_by(&String.downcase(&1.name))
           |> Enum.take(50)
           |> Enum.map(
             &Map.take(&1, [
               :id,
               :name,
               :sku,
               :description,
               :item_type,
               :unit_price,
               :revenue_account_id
             ])
           )
       }}
    end
  end

  defp run("find_invoices", input, actor, _turn, _selection) do
    with {:ok, invoices} <-
           Finance.list_canonical_invoices(
             Assistant.opts(actor) ++
               [load: [:customer], query: [sort: [inserted_at: :desc], limit: 100]]
           ) do
      query = String.downcase(input["query"] || "")

      invoices =
        invoices
        |> Enum.map(&Assistant.invoice_summary/1)
        |> Enum.filter(fn invoice ->
          String.contains?(
            String.downcase("#{invoice.document_number} #{invoice.customer_name}"),
            query
          )
        end)
        |> Enum.take(20)

      {:ok, %{invoices: invoices}}
    end
  end

  defp run("find_customers", input, actor, _turn, _selection) do
    with {:ok, customers} <- Finance.list_canonical_customers(Assistant.opts(actor)) do
      query = String.downcase(input["query"])

      {:ok,
       %{
         customers:
           customers
           |> Enum.filter(&String.contains?(String.downcase(&1.name || ""), query))
           |> Enum.take(20)
           |> Enum.map(&Map.take(&1, [:id, :name]))
       }}
    end
  end

  defp run("find_accounts", input, actor, _turn, _selection) do
    with {:ok, accounts} <- Ledger.list_canonical_accounts(Assistant.opts(actor)) do
      query = String.downcase(input["query"])

      {:ok,
       %{
         accounts:
           accounts
           |> Enum.filter(&String.contains?(String.downcase(&1.name), query))
           |> Enum.map(&Map.take(&1, [:id, :name, :code, :type, :active]))
       }}
    end
  end

  defp run("find_payments", input, actor, _turn, _selection) do
    with {:ok, payments} <-
           Finance.list_canonical_payments(
             Keyword.put(Assistant.opts(actor), :query,
               filter: [customer_id: input["customer_id"]],
               sort: [inserted_at: :desc],
               limit: 30
             )
           ) do
      {:ok,
       %{
         payments:
           Enum.map(
             payments,
             &Map.take(&1, [:id, :amount, :currency, :occurred_at, :status, :invoice_id])
           )
       }}
    end
  end

  defp run(name, input, actor, turn, selection) do
    kind =
      %{
        "categorize_bank_transactions" => :bank_categorization,
        "suggest_category" => :category,
        "draft_journal_entry" => :journal_entry,
        "draft_invoice" => :invoice,
        "prepare_payment" => :payment,
        "update_invoice_extraction" => :invoice_extraction
      }[name]

    Commands.prepare(actor, kind, input, turn, selection)
  end

  defp tool(name, description, properties, required) do
    %{
      name: name,
      description: description,
      input_schema: %{
        type: "object",
        additionalProperties: false,
        properties: properties,
        required: required
      }
    }
  end
end
