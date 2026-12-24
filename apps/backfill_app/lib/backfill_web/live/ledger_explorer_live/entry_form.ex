# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLive.EntryForm do
  @moduledoc """
  Event handlers and init functions for the journal entry form in Ledger Explorer.

  All public functions accept `(params, socket)` or `(socket)` and return
  `{:noreply, socket}` or a socket — intended to be called from
  `LedgerExplorerLive.handle_event/3` and `LedgerExplorerLive.handle_params/3`.
  """
  import Phoenix.LiveView, only: [put_flash: 3, push_patch: 2]
  import Phoenix.Component, only: [assign: 3]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Actor
  alias Backfill.Documents.RecordDisplay
  alias Backfill.Domains.Ledger
  alias Backfill.Inbound.Finance.JournalEntryWorkflow
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Provenance.Adapters.ManualJournalEntry, as: ManualJournalAdapter
  alias Backfill.Provenance.Digest
  alias Backfill.TokenSalts
  alias BackfillWeb.LedgerExplorerLive.Data
  alias BackfillWeb.LedgerExplorerLive.PolicyReview

  @form_command_max_age 86_400

  # ============================================================================
  # Form Initialization (called from handle_params)
  # ============================================================================

  def init_new_entry(socket, params \\ %{}) do
    today = Date.utc_today() |> Date.to_iso8601()

    form_data = %{
      "entry_date" => today,
      "entry_number" => "",
      "memo" => "",
      "post_mode" => "draft"
    }

    prefill_account = params["prefill_account"] || ""

    form_lines = [
      %{
        "line_ref" => Ecto.UUID.generate(),
        "account_id" => prefill_account,
        "debit_amount" => "",
        "credit_amount" => "",
        "memo" => "",
        "dimensions" => %{}
      },
      %{
        "line_ref" => Ecto.UUID.generate(),
        "account_id" => "",
        "debit_amount" => "",
        "credit_amount" => "",
        "memo" => "",
        "dimensions" => %{}
      }
    ]

    socket
    |> assign(:panel_mode, :new)
    |> assign(:page_title, "New Journal Entry")
    |> assign(:form_data, form_data)
    |> assign(:form_lines, form_lines)
    |> assign(:form_errors, %{})
    |> assign(:editing_entry, nil)
    |> assign(:line_account_search, %{})
    |> assign(:line_account_dropdown_open, nil)
    |> assign_form_command(:create, nil)
  end

  # Form hydration mirrors the complete stable line and amount state.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def init_edit_entry(socket, entry_id) do
    tenant = socket.assigns.tenant

    case Ledger.read_one_journal_entry(entry_id,
           actor: socket.assigns[:actor],
           tenant: tenant.id,
           load: [:lines]
         ) do
      {:ok, entry} ->
        if entry.status != :draft do
          socket
          |> put_flash(:error, "Only draft entries can be edited")
          |> push_patch(to: ~p"/ledger/entries/#{entry_id}?#{socket.assigns.entry_params}")
        else
          form_data = %{
            "entry_date" => Date.to_iso8601(entry.entry_date),
            "entry_number" => entry.entry_number || "",
            "memo" => entry.memo || "",
            "post_mode" => "draft"
          }

          form_lines =
            (entry.lines || [])
            |> Enum.sort_by(& &1.line_number)
            |> Enum.map(fn line ->
              %{
                "line_ref" => line.source_line_id || "journal-line:#{line.id}",
                "account_id" => line.account_id,
                "debit_amount" =>
                  if(line.debit_amount, do: Decimal.to_string(line.debit_amount), else: ""),
                "credit_amount" =>
                  if(line.credit_amount, do: Decimal.to_string(line.credit_amount), else: ""),
                "memo" => line.memo || "",
                "dimensions" => line.dimensions || %{}
              }
            end)

          socket
          |> assign(:panel_mode, :edit)
          |> assign(
            :page_title,
            "Edit Journal Entry • #{RecordDisplay.label(entry)}"
          )
          |> assign(:form_data, form_data)
          |> assign(:form_lines, form_lines)
          |> assign(:form_errors, %{})
          |> assign(:editing_entry, entry)
          |> assign(:line_account_search, %{})
          |> assign(:line_account_dropdown_open, nil)
          |> assign_form_command(:update_draft, entry.id)
        end

      {:error, _} ->
        socket
        |> put_flash(:error, "Entry not found")
        |> push_patch(to: ~p"/ledger?#{socket.assigns.entry_params}")
    end
  end

  def init_duplicate_entry(socket, entry_id) do
    tenant = socket.assigns.tenant

    case Ledger.read_one_journal_entry(entry_id,
           actor: socket.assigns[:actor],
           tenant: tenant.id,
           load: [:lines]
         ) do
      {:ok, entry} ->
        today = Date.utc_today() |> Date.to_iso8601()

        form_data = %{
          "entry_date" => today,
          "entry_number" => "",
          "memo" => entry.memo || "",
          "post_mode" => "draft"
        }

        form_lines =
          (entry.lines || [])
          |> Enum.sort_by(& &1.line_number)
          |> Enum.map(fn line ->
            %{
              "line_ref" => Ecto.UUID.generate(),
              "account_id" => line.account_id,
              "debit_amount" =>
                if(line.debit_amount, do: Decimal.to_string(line.debit_amount), else: ""),
              "credit_amount" =>
                if(line.credit_amount, do: Decimal.to_string(line.credit_amount), else: ""),
              "memo" => line.memo || "",
              "dimensions" => line.dimensions || %{}
            }
          end)

        socket
        |> assign(:panel_mode, :duplicate)
        |> assign(
          :page_title,
          "Duplicate Journal Entry • #{RecordDisplay.label(entry)}"
        )
        |> assign(:form_data, form_data)
        |> assign(:form_lines, form_lines)
        |> assign(:form_errors, %{})
        |> assign(:editing_entry, nil)
        |> assign(:line_account_search, %{})
        |> assign(:line_account_dropdown_open, nil)
        |> assign_form_command(:create, nil)

      {:error, _} ->
        socket
        |> put_flash(:error, "Entry not found")
        |> push_patch(to: ~p"/ledger?#{socket.assigns.entry_params}")
    end
  end

  # ============================================================================
  # handle_event delegates
  # ============================================================================

  def handle_validate_form(%{"entry" => entry_params, "lines" => lines_params}, socket) do
    form_data =
      Map.merge(socket.assigns.form_data, %{
        "entry_date" => entry_params["entry_date"],
        "entry_number" => entry_params["entry_number"],
        "memo" => entry_params["memo"],
        "post_mode" => entry_params["post_mode"]
      })

    existing_lines = socket.assigns.form_lines

    form_lines =
      lines_params
      |> Enum.sort_by(fn {index, _} -> String.to_integer(index) end)
      |> Enum.map(fn {index_str, line} ->
        idx = String.to_integer(index_str)
        existing = Enum.at(existing_lines, idx, %{})

        account_id =
          if Map.has_key?(line, "account_id"),
            do: line["account_id"],
            else: existing["account_id"]

        line
        |> Map.put("account_id", account_id)
        |> Map.put("line_ref", existing["line_ref"])
        |> Map.put("dimensions", existing["dimensions"] || %{})
      end)

    {:noreply,
     socket
     |> assign(:form_data, form_data)
     |> assign(:form_lines, form_lines)
     |> resign_form_command()}
  end

  def handle_validate_form(%{"entry" => entry_params}, socket) do
    form_data =
      Map.merge(socket.assigns.form_data, %{
        "entry_date" => entry_params["entry_date"],
        "entry_number" => entry_params["entry_number"],
        "memo" => entry_params["memo"],
        "post_mode" => entry_params["post_mode"]
      })

    {:noreply, socket |> assign(:form_data, form_data) |> resign_form_command()}
  end

  def handle_recover_form(
        %{"_journal_entry_form_command" => token} = params,
        socket
      ) do
    fresh_command = socket.assigns.journal_entry_form_command

    with {:ok, claims} <-
           verify_form_claims(
             socket,
             token,
             fresh_command.action,
             fresh_command.target_document_id
           ),
         {:ok, form_data, form_lines} <- recover_form_state(params, socket.assigns.accounts),
         true <-
           secure_digest_match?(
             claims["form_state_digest"],
             form_state_digest(form_data, form_lines)
           ) do
      {:noreply,
       socket
       |> assign(:form_data, form_data)
       |> assign(:form_lines, form_lines)
       |> assign(:form_errors, %{})
       |> assign(:line_account_search, %{})
       |> assign(:line_account_dropdown_open, nil)
       |> assign(:journal_entry_form_command, %{
         action: fresh_command.action,
         command_key: claims["command_key"],
         expected_base: claims["expected_base"],
         target_document_id: fresh_command.target_document_id,
         token: token
       })}
    else
      _invalid -> reject_form_recovery(socket)
    end
  end

  def handle_recover_form(_params, socket), do: reject_form_recovery(socket)

  def handle_add_line(_params, socket) do
    new_line = %{
      "line_ref" => Ecto.UUID.generate(),
      "account_id" => "",
      "debit_amount" => "",
      "credit_amount" => "",
      "memo" => "",
      "dimensions" => %{}
    }

    {:noreply,
     socket
     |> assign(:form_lines, socket.assigns.form_lines ++ [new_line])
     |> resign_form_command()}
  end

  def handle_remove_line(%{"index" => index}, socket) do
    index = String.to_integer(index)
    form_lines = List.delete_at(socket.assigns.form_lines, index)
    {:noreply, socket |> assign(:form_lines, form_lines) |> resign_form_command()}
  end

  def handle_filter_line_accounts(index_str, %{"value" => search}, socket) do
    index = String.to_integer(index_str)
    accounts = socket.assigns.accounts
    options = account_options(accounts)

    filtered =
      if search == "" do
        options
      else
        search_lower = String.downcase(search)

        Enum.filter(options, fn opt ->
          String.contains?(String.downcase(opt.name), search_lower)
        end)
      end

    {:noreply,
     socket
     |> assign(:line_account_search, Map.put(socket.assigns.line_account_search, index, search))
     |> assign(:line_account_dropdown_open, index)
     |> assign(:filtered_line_accounts, filtered)}
  end

  def handle_select_line_account(index_str, %{"id" => account_id}, socket) do
    index = String.to_integer(index_str)
    form_lines = socket.assigns.form_lines

    updated_lines =
      List.update_at(form_lines, index, fn line ->
        Map.put(line, "account_id", account_id)
      end)

    {:noreply,
     socket
     |> assign(:form_lines, updated_lines)
     |> assign(:line_account_dropdown_open, nil)
     |> assign(:line_account_search, Map.delete(socket.assigns.line_account_search, index))
     |> resign_form_command()}
  end

  def handle_select_line_account_close(_params, socket) do
    {:noreply,
     socket
     |> assign(:line_account_dropdown_open, nil)
     |> assign(:line_account_search, %{})}
  end

  # Validation, signed-command recovery, persistence, and optional post are one form boundary.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def handle_save_entry(
        %{"entry" => entry_params, "lines" => lines_params} = all_params,
        socket
      ) do
    tenant = socket.assigns.tenant
    accounts = socket.assigns.accounts

    account_lookup = Map.new(accounts, fn account -> {account.id, account} end)

    existing_lines = socket.assigns.form_lines

    lines =
      lines_params
      |> Enum.sort_by(fn {index, _} -> String.to_integer(index) end)
      |> Enum.with_index(1)
      |> Enum.map(fn {{index_str, line}, line_number} ->
        idx = String.to_integer(index_str)
        existing = Enum.at(existing_lines, idx, %{})

        account_id =
          if Map.has_key?(line, "account_id"),
            do: line["account_id"],
            else: existing["account_id"]

        account = Map.get(account_lookup, account_id)
        dims = existing["dimensions"] || %{}

        %{
          "line_number" => line_number,
          "line_ref" => existing["line_ref"],
          "account_id" => account && account.id,
          "account_code" => account && account.code,
          "debit_amount" => parse_decimal(line["debit_amount"]),
          "credit_amount" => parse_decimal(line["credit_amount"]),
          "description" => line["memo"],
          "dimensions" => dims
        }
      end)
      |> Enum.filter(fn line ->
        line["account_id"] != nil &&
          (line["debit_amount"] != nil || line["credit_amount"] != nil)
      end)

    {total_debits, total_credits} = calculate_lines_totals(lines)

    cond do
      lines == [] ->
        {:noreply,
         socket
         |> put_flash(:error, "Entry must have at least one line with an account and amount.")}

      not Decimal.equal?(total_debits, total_credits) ->
        {:noreply,
         socket
         |> put_flash(:error, "Entry must be balanced. Debits must equal credits.")}

      true ->
        save_action = all_params["save_action"]

        post_mode =
          case save_action do
            "save_and_close" -> "post"
            _ -> entry_params["post_mode"] || "draft"
          end

        existing_entry = socket.assigns.editing_entry
        form_action = if(existing_entry, do: :update_draft, else: :create)

        with {:ok, form_command} <-
               verify_form_command(socket, all_params, form_action, existing_entry),
             workflow_opts <-
               workflow_opts(
                 tenant,
                 socket,
                 all_params,
                 form_action,
                 form_command.command_key,
                 existing_entry && existing_entry.id,
                 form_command.expected_base
               ) do
          result =
            if existing_entry do
              update_payload = %{
                "source_system" => existing_entry.source_system || "manual",
                "source_id" =>
                  existing_entry.source_id || existing_entry.entry_number || existing_entry.id,
                "entry_date" => entry_params["entry_date"],
                "entry_number" => entry_params["entry_number"],
                "memo" => entry_params["memo"],
                "lines" => lines
              }

              JournalEntryWorkflow.update_draft(existing_entry, update_payload, workflow_opts)
            else
              entry_payload = %{
                "source_system" => "manual",
                "entry_date" => entry_params["entry_date"],
                "entry_number" => entry_params["entry_number"],
                "memo" => entry_params["memo"],
                "status" => "draft",
                "lines" => lines
              }

              JournalEntryWorkflow.create(tenant.id, entry_payload, workflow_opts)
            end

          case result do
            {:ok, entry} ->
              final_result =
                if post_mode == "post" do
                  post_opts =
                    workflow_opts(
                      tenant,
                      socket,
                      all_params,
                      :post,
                      form_command.command_key <> ":post",
                      entry.id
                    )

                  JournalEntryWorkflow.post(entry, post_opts)
                else
                  {:ok, entry}
                end

              case final_result do
                {:ok, final_entry} ->
                  socket =
                    put_flash(
                      socket,
                      :info,
                      "Journal entry #{if post_mode == "post", do: "posted", else: "saved as draft"}."
                    )

                  # Navigation is the terminal branch of the authenticated save/post command.
                  # credo:disable-for-next-line Credo.Check.Refactor.Nesting
                  case save_action do
                    "save" ->
                      {:noreply,
                       push_patch(socket,
                         to: ~p"/ledger/entries/#{final_entry.id}?#{socket.assigns.entry_params}"
                       )}

                    _close ->
                      {:noreply,
                       push_patch(socket, to: ~p"/ledger?#{socket.assigns.entry_params}")}
                  end

                {:error, post_error} ->
                  {:noreply,
                   socket
                   |> assign_period_closed_or_flash(
                     all_params,
                     post_error,
                     "Entry saved but failed to post: #{inspect(post_error)}"
                   )}
              end

            {:error, error} ->
              {:noreply,
               socket
               |> assign_period_closed_or_flash(
                 all_params,
                 error,
                 "Failed to save entry: #{inspect(error)}"
               )}
          end
        else
          {:error, reason} ->
            {:noreply, put_flash(socket, :error, "Journal command expired: #{inspect(reason)}")}
        end
    end
  end

  def handle_unlock_period_entry(%{"period_unlock" => %{"password" => password} = unlock}, socket)
      when is_binary(password) do
    case {socket.assigns[:period_unlock_modal], Map.fetch(unlock, "review_token")} do
      {%{action: :save_entry, params: params, can_override: true}, :error} ->
        socket =
          socket
          |> assign(:period_unlock_modal, nil)
          |> Phoenix.LiveView.clear_flash()

        params
        |> Map.put("period_unlock_password", password)
        |> handle_save_entry(socket)

      {%{action: :post_entry, entry_id: entry_id, can_override: true}, :error} ->
        handle_unlock_period_post(entry_id, password, socket)

      {%{action: :approve_policy_draft, review: %{"token" => token} = review, can_override: true},
       {:ok, token}} ->
        PolicyReview.approve(socket, review, password)

      _ ->
        {:noreply,
         put_flash(socket, :error, "Review the current entry before unlocking the period.")}
    end
  end

  def handle_unlock_period_entry(_params, socket),
    do: {:noreply, put_flash(socket, :error, "Closing-date password is required.")}

  def handle_close_period_unlock_modal(_params, socket) do
    {:noreply, assign(socket, :period_unlock_modal, nil)}
  end

  # ============================================================================
  # handle_info delegates
  # ============================================================================

  def handle_line_account_selected(%{id: account_id, transaction_id: index_str}, socket) do
    index = String.to_integer(index_str)
    form_lines = socket.assigns.form_lines

    updated_lines =
      List.update_at(form_lines, index, fn line ->
        Map.put(line, "account_id", account_id)
      end)

    {:noreply, socket |> assign(:form_lines, updated_lines) |> resign_form_command()}
  end

  # ============================================================================
  # Public helpers (called from LiveView and render template)
  # ============================================================================

  def update_line_dimension(socket, index_str, key, value) do
    index = String.to_integer(index_str)
    form_lines = socket.assigns.form_lines

    updated_lines =
      List.update_at(form_lines, index, fn line ->
        dims = line["dimensions"] || %{}
        updated_dims = if value == "", do: Map.delete(dims, key), else: Map.put(dims, key, value)
        Map.put(line, "dimensions", updated_dims)
      end)

    socket
    |> assign(:form_lines, updated_lines)
    |> resign_form_command()
  end

  # ============================================================================
  # Public helpers (called from render template)
  # ============================================================================

  def account_options(accounts) do
    BackfillWeb.Helpers.AccountOptions.hierarchical_account_options(accounts)
    |> Enum.map(fn opt ->
      account = Enum.find(accounts, &(&1.id == opt.id))
      code = account && account.code

      display_name =
        case {code, opt.full_name} do
          {nil, name} -> name || ""
          {c, nil} -> c
          {c, name} -> "#{c} - #{name}"
        end

      %{
        id: opt.id,
        name: opt.name,
        depth: opt.depth,
        secondary: opt.secondary,
        full_name: display_name
      }
    end)
  end

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp calculate_lines_totals(lines) do
    Enum.reduce(lines, {Decimal.new("0"), Decimal.new("0")}, fn line, {debits, credits} ->
      debit = line["debit_amount"] || Decimal.new("0")
      credit = line["credit_amount"] || Decimal.new("0")
      {Decimal.add(debits, debit), Decimal.add(credits, credit)}
    end)
  end

  defp parse_decimal(nil), do: nil
  defp parse_decimal(""), do: nil

  defp parse_decimal(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} ->
        if Decimal.equal?(decimal, Decimal.new("0")), do: nil, else: decimal

      _ ->
        nil
    end
  end

  defp parse_decimal(value) do
    decimal = Decimal.new(value)
    if Decimal.equal?(decimal, Decimal.new("0")), do: nil, else: decimal
  end

  defp workflow_opts(
         tenant,
         socket,
         params,
         action,
         command_key,
         target_document_id,
         expected_base \\ nil
       ) do
    provenance = [
      surface: :ui,
      action: action,
      idempotency_key: command_key,
      target_document_id: target_document_id
    ]

    provenance =
      case expected_base do
        %{
          "document_content_hash" => _document_content_hash,
          "version_content_hash" => version_content_hash,
          "version_id" => version_id
        } ->
          provenance ++
            [
              expected_base_version_id: version_id,
              expected_base_content_hash: version_content_hash
            ]

        nil ->
          provenance
      end

    [
      tenant: tenant.id,
      actor: socket.assigns[:actor],
      actor_provenance: provenance
    ]
    |> maybe_put_period_unlock_context(params["period_unlock_password"])
  end

  defp maybe_put_period_unlock_context(opts, password) when is_binary(password) do
    password = String.trim(password)

    if password == "" do
      opts
    else
      Keyword.put(
        opts,
        :context,
        PeriodLock.context_for_password(password,
          reason: "Manual journal entry override",
          context: %{"source" => "ledger_explorer"}
        )
      )
    end
  end

  defp maybe_put_period_unlock_context(opts, _password), do: opts

  defp assign_period_closed_or_flash(socket, params, error, fallback_message) do
    if PeriodLock.period_closed?(error) do
      Data.assign_period_closed_modal(
        preserve_submitted_form_state(socket, params),
        %{
          action: :save_entry,
          params: Map.delete(params, "period_unlock_password")
        },
        error
      )
    else
      put_flash(socket, :error, fallback_message)
    end
  end

  defp preserve_submitted_form_state(
         socket,
         %{"entry" => entry_params, "lines" => lines_params} = params
       ) do
    socket
    |> assign(:form_data, submitted_form_data(socket.assigns.form_data, entry_params, params))
    |> assign(:form_lines, submitted_form_lines(socket.assigns.form_lines, lines_params))
  end

  defp preserve_submitted_form_state(socket, %{"entry" => entry_params} = params) do
    assign(
      socket,
      :form_data,
      submitted_form_data(socket.assigns.form_data, entry_params, params)
    )
  end

  defp preserve_submitted_form_state(socket, _params), do: socket

  defp submitted_form_data(existing_data, entry_params, params) do
    post_mode =
      case params["save_action"] do
        "save_and_close" -> "post"
        _ -> entry_params["post_mode"] || "draft"
      end

    Map.merge(existing_data || %{}, %{
      "entry_date" => entry_params["entry_date"],
      "entry_number" => entry_params["entry_number"],
      "memo" => entry_params["memo"],
      "post_mode" => post_mode
    })
  end

  defp submitted_form_lines(existing_lines, lines_params) do
    existing_lines = existing_lines || []

    lines_params
    |> Enum.sort_by(fn {index, _} -> String.to_integer(index) end)
    |> Enum.map(fn {index_str, line} ->
      idx = String.to_integer(index_str)
      existing = Enum.at(existing_lines, idx, %{})

      account_id =
        if Map.has_key?(line, "account_id"),
          do: line["account_id"],
          else: existing["account_id"]

      line
      |> Map.put("account_id", account_id)
      |> Map.put("dimensions", existing["dimensions"] || %{})
    end)
  end

  defp handle_unlock_period_post(entry_id, password, socket) do
    tenant = socket.assigns.tenant

    socket =
      socket
      |> assign(:period_unlock_modal, nil)
      |> Phoenix.LiveView.clear_flash()

    case Ledger.read_one_journal_entry(entry_id, actor: socket.assigns[:actor], tenant: tenant.id) do
      {:ok, entry} ->
        case JournalEntryWorkflow.post(
               entry,
               workflow_opts(
                 tenant,
                 socket,
                 %{"period_unlock_password" => password},
                 :post,
                 "ledger-post:#{entry.id}",
                 entry.id
               )
             ) do
          {:ok, _posted} ->
            {:noreply,
             socket
             |> put_flash(:success, "Journal entry posted successfully.")
             |> Data.load_entries()
             |> Data.reload_selected_entry(entry_id)}

          {:error, error} ->
            {:noreply,
             if PeriodLock.period_closed?(error) do
               Data.assign_period_closed_modal(
                 socket,
                 %{action: :post_entry, entry_id: entry_id},
                 error
               )
             else
               put_flash(socket, :error, "Failed to post: #{inspect(error)}")
             end}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Journal entry not found.")}
    end
  end

  defp assign_form_command(socket, action, target_document_id) do
    assign_signed_form_command(
      socket,
      action,
      target_document_id,
      Ecto.UUID.generate(),
      current_expected_base!(socket, action, target_document_id)
    )
  end

  defp resign_form_command(socket) do
    command = socket.assigns.journal_entry_form_command

    assign_signed_form_command(
      socket,
      command.action,
      command.target_document_id,
      command.command_key,
      command.expected_base
    )
  end

  defp assign_signed_form_command(
         socket,
         action,
         target_document_id,
         command_key,
         expected_base
       ) do
    claims = %{
      "action" => Atom.to_string(action),
      "actor_id" => Actor.user_id(socket.assigns[:actor]),
      "command_key" => command_key,
      "expected_base" => expected_base,
      "form_state_digest" =>
        form_state_digest(socket.assigns.form_data, socket.assigns.form_lines),
      "target_document_id" => target_document_id,
      "tenant_id" => socket.assigns.tenant.id
    }

    token =
      Phoenix.Token.sign(
        BackfillWeb.Endpoint,
        TokenSalts.salt!(:journal_entry_form_command),
        claims
      )

    assign(socket, :journal_entry_form_command, %{
      action: action,
      command_key: command_key,
      expected_base: expected_base,
      target_document_id: target_document_id,
      token: token
    })
  end

  defp verify_form_command(socket, params, action, entry) do
    token = params["_journal_entry_form_command"] || ""

    with {:ok, claims} <- verify_form_claims(socket, token, action, entry && entry.id),
         {:ok, form_data, form_lines} <- recover_form_state(params, socket.assigns.accounts),
         true <-
           secure_digest_match?(
             claims["form_state_digest"],
             form_state_digest(form_data, form_lines)
           ) do
      {:ok,
       %{
         command_key: claims["command_key"],
         expected_base: claims["expected_base"]
       }}
    else
      _invalid -> {:error, :invalid_form_command}
    end
  end

  defp verify_form_claims(socket, token, action, target_document_id) do
    with {:ok, claims} <-
           Phoenix.Token.verify(
             BackfillWeb.Endpoint,
             TokenSalts.salt!(:journal_entry_form_command),
             token,
             max_age: @form_command_max_age
           ),
         true <- claims["tenant_id"] == socket.assigns.tenant.id,
         true <- claims["actor_id"] == Actor.user_id(socket.assigns[:actor]),
         true <- claims["action"] == Atom.to_string(action),
         true <- claims["target_document_id"] == target_document_id,
         command_key when is_binary(command_key) and command_key != "" <- claims["command_key"],
         {:ok, _uuid} <- Ecto.UUID.cast(command_key),
         digest when is_binary(digest) <- claims["form_state_digest"],
         true <- byte_size(digest) == 64,
         {:ok, current_base} <- current_expected_base(socket, action, target_document_id),
         true <- expected_base_matches?(claims["expected_base"], current_base) do
      {:ok, claims}
    else
      _invalid -> {:error, :invalid_form_command}
    end
  end

  defp current_expected_base(_socket, :create, nil), do: {:ok, nil}

  defp current_expected_base(socket, action, target_document_id)
       when action in [:update_draft, :reverse] and is_binary(target_document_id) do
    case socket.assigns[:editing_entry] do
      %{id: ^target_document_id} = entry ->
        ManualJournalAdapter.recovery_base(socket.assigns.tenant.id, entry)

      _missing_or_wrong_target ->
        {:error, :manual_journal_recovery_target_missing}
    end
  end

  defp current_expected_base(_socket, _action, _target_document_id),
    do: {:error, :manual_journal_recovery_target_missing}

  defp current_expected_base!(socket, action, target_document_id) do
    case current_expected_base(socket, action, target_document_id) do
      {:ok, expected_base} -> expected_base
      {:error, reason} -> raise ArgumentError, "cannot bind journal form base: #{inspect(reason)}"
    end
  end

  defp expected_base_matches?(nil, nil), do: true

  defp expected_base_matches?(
         %{
           "document_content_hash" => claimed_document_hash,
           "version_content_hash" => claimed_version_hash,
           "version_id" => claimed_version_id
         },
         %{
           "document_content_hash" => current_document_hash,
           "version_content_hash" => current_version_hash,
           "version_id" => current_version_id
         }
       ) do
    claimed_version_id == current_version_id and
      secure_digest_match?(claimed_document_hash, current_document_hash) and
      secure_digest_match?(claimed_version_hash, current_version_hash)
  end

  defp expected_base_matches?(_claimed, _current), do: false

  defp form_state_digest(form_data, form_lines) do
    Digest.component("manual-journal-form-state", normalized_form_state(form_data, form_lines))
  end

  defp secure_digest_match?(claimed, current)
       when is_binary(claimed) and is_binary(current) and byte_size(claimed) == byte_size(current),
       do: Plug.Crypto.secure_compare(claimed, current)

  defp secure_digest_match?(_claimed, _current), do: false

  defp recover_form_state(
         %{"entry" => entry_params, "lines" => lines_params},
         accounts
       )
       when is_map(entry_params) and is_map(lines_params) do
    account_ids = MapSet.new(accounts, & &1.id)

    with {:ok, indexed_lines} <- ordered_form_lines(lines_params),
         true <- indexed_lines != [],
         {:ok, form_lines} <- recover_form_lines(indexed_lines, account_ids) do
      form_data = %{
        "entry_date" => Map.get(entry_params, "entry_date", ""),
        "entry_number" => Map.get(entry_params, "entry_number", ""),
        "memo" => Map.get(entry_params, "memo", ""),
        "post_mode" => Map.get(entry_params, "post_mode", "draft")
      }

      if Enum.all?(Map.values(form_data), &is_binary/1) do
        {:ok, form_data, Enum.reverse(form_lines)}
      else
        {:error, :invalid_form_state}
      end
    else
      _invalid -> {:error, :invalid_form_state}
    end
  end

  defp recover_form_state(_params, _accounts),
    do: {:error, :invalid_form_state}

  defp recover_form_lines(indexed_lines, account_ids) do
    Enum.reduce_while(indexed_lines, {:ok, []}, fn {_index, line_params}, {:ok, lines} ->
      case form_line_from_params(line_params, account_ids) do
        {:ok, line} -> {:cont, {:ok, [line | lines]}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp ordered_form_lines(lines_params) do
    lines_params
    |> Enum.reduce_while({:ok, []}, fn
      {index, line}, {:ok, lines} when is_binary(index) and is_map(line) ->
        case Integer.parse(index) do
          {parsed, ""} when parsed >= 0 -> {:cont, {:ok, [{parsed, line} | lines]}}
          _invalid -> {:halt, :error}
        end

      _invalid, _acc ->
        {:halt, :error}
    end)
    |> case do
      {:ok, lines} ->
        sorted = Enum.sort_by(lines, &elem(&1, 0))

        if Enum.map(sorted, &elem(&1, 0)) == Enum.to_list(0..(length(sorted) - 1)) do
          {:ok, sorted}
        else
          {:error, :invalid_form_state}
        end

      :error ->
        {:error, :invalid_form_state}
    end
  end

  defp form_line_from_params(params, account_ids) do
    line_ref = Map.get(params, "line_ref")
    account_id = Map.get(params, "account_id", "")

    dimensions =
      case Map.get(params, "_dimensions") do
        encoded when is_binary(encoded) -> Jason.decode(encoded)
        _invalid -> :error
      end

    with true <- is_binary(line_ref) and line_ref != "",
         true <- is_binary(account_id),
         true <- account_id == "" or MapSet.member?(account_ids, account_id),
         {:ok, dimensions} when is_map(dimensions) <- dimensions,
         memo when is_binary(memo) <- Map.get(params, "memo", ""),
         debit when is_binary(debit) <- Map.get(params, "debit_amount", ""),
         credit when is_binary(credit) <- Map.get(params, "credit_amount", "") do
      dimensions = merge_submitted_dimensions(params, dimensions)

      {:ok,
       %{
         "line_ref" => line_ref,
         "account_id" => account_id,
         "debit_amount" => debit,
         "credit_amount" => credit,
         "memo" => memo,
         "dimensions" => dimensions
       }}
    else
      _invalid -> :error
    end
  end

  defp merge_submitted_dimensions(params, dimensions) do
    Enum.reduce(
      [{"dimension_class", "class"}, {"dimension_location", "location"}],
      dimensions,
      fn {param, key}, current ->
        case Map.fetch(params, param) do
          {:ok, ""} -> Map.delete(current, key)
          {:ok, value} when is_binary(value) -> Map.put(current, key, value)
          _missing_or_invalid -> current
        end
      end
    )
  end

  defp normalized_form_state(form_data, form_lines) do
    %{
      "entry" => %{
        "entry_date" => Map.get(form_data, "entry_date", ""),
        "entry_number" => Map.get(form_data, "entry_number", ""),
        "memo" => Map.get(form_data, "memo", ""),
        "post_mode" => Map.get(form_data, "post_mode", "draft")
      },
      "lines" =>
        Enum.map(form_lines, fn line ->
          %{
            "line_ref" => Map.get(line, "line_ref", ""),
            "account_id" => Map.get(line, "account_id", ""),
            "debit_amount" => Map.get(line, "debit_amount", ""),
            "credit_amount" => Map.get(line, "credit_amount", ""),
            "memo" => Map.get(line, "memo", ""),
            "dimensions" => Map.get(line, "dimensions", %{})
          }
        end)
    }
  end

  defp reject_form_recovery(socket) do
    {:noreply, put_flash(socket, :error, "Journal entry form session could not be recovered")}
  end
end
