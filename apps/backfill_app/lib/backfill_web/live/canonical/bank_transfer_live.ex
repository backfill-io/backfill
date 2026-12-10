# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.BankTransferLive do
  @moduledoc """
  LiveView for bank transfer management.

  Features:
  - List view of all transfers with shared ListPageLayout
  - Create/edit transfers between accounts
  - Pre-select from/to account when navigating from account register
  - Grouping, sorting, column picker, filters
  - Saved views
  """
  use BackfillWeb, :live_view

  alias BackfillWeb.Helpers.ListPage.Events

  alias BackfillWeb.Live.Canonical.DocumentEditor

  alias Backfill.Contracts.Surface.BankTransferProjectionData
  alias Backfill.Contracts.Surface.BankTransferProjectionMetadata
  alias Backfill.Csv.ResourceExporter
  alias Backfill.Domains.Banking
  alias Backfill.Finance.CashList
  alias Backfill.Inbound.Finance.BankTransferWorkflow
  alias BackfillWeb.Api.BankTransfers.Params
  alias BackfillWeb.Api.BankTransfers.Payloads
  alias BackfillWeb.Canonical.BankTransferLive.Provenance, as: BankTransferProvenance
  alias BackfillWeb.Canonical.BankTransferLive.Views
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.ListConfigs.BankTransferListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  import BackfillWeb.Helpers.Formatting, only: [truncate_id: 1]

  import BackfillWeb.Helpers.ListPage.Parsing,
    only: [parse_date: 1, parse_decimal: 1, presence: 1]

  @filter_spec [
    search: "q",
    from_acct: "from_acct",
    to_acct: "to_acct",
    status: "status",
    source: "source",
    date_from: "from",
    date_to: "to"
  ]
  use BackfillWeb.ListPage,
    config_module: BankTransferListConfig,
    resource_name: :transfers,
    load_fn: :load_transfers,
    push_url_fn: :push_url_params,
    select_fn: :select_transfer,
    clear_fn: :clear_selection,
    selected_record_key: :selected_transfer,
    load_detail_fn: :load_transfer_detail,
    contract: Backfill.Contracts.Surface.BankTransfer,
    saved_views: %{
      scope: :transfers,
      base_path: "/transfers",
      filter_keys: %{
        "q" => :search,
        "from_acct" => :from_acct,
        "to_acct" => :to_acct,
        "status" => :status,
        "source" => :source,
        "from" => :date_from,
        "to" => :date_to
      }
    }

  @impl true
  def mount(params, _session, socket) do
    tenant = socket.assigns.selected_tenant
    form_command_key = Ecto.UUID.generate()

    socket =
      socket
      |> Mount.init_list_assigns(
        config_module: BankTransferListConfig,
        resource_name: :transfers,
        selected_record_key: :selected_transfer
      )
      |> assign(:page_title, "Bank Transfers")
      |> assign(:grouped_transfers, %{})
      |> assign(:from_account_id, nil)
      |> assign(:to_account_id, nil)
      |> assign(:journal_entries, [])
      |> assign(:activity_timeline, [])
      |> assign(:account_options, [])
      |> assign(:transfer_detail_calculation, nil)
      |> assign(:bank_transfer_form_command_key, form_command_key)
      |> assign(
        :bank_transfer_form_command_token,
        BankTransferProvenance.sign_form_command(
          socket.assigns.live_action,
          socket.assigns[:actor],
          tenant.id,
          params["id"],
          form_command_key
        )
      )
      |> assign(:bank_transfer_action_command_key, Ecto.UUID.generate())
      |> assign(:bank_transfer_bulk_command_key, Ecto.UUID.generate())
      |> assign(:filters, %{
        search: "",
        from_acct: "",
        to_acct: "",
        status: "",
        source: "",
        date_from: "",
        date_to: ""
      })

    socket =
      if connected?(socket) do
        socket
        |> load_account_options()
        |> load_saved_views()
      else
        socket
      end

    {:ok, socket, layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      assign(
        socket,
        :bank_transfer_form_command_token,
        BankTransferProvenance.sign_form_command(
          socket.assigns.live_action,
          socket.assigns[:actor],
          socket.assigns.selected_tenant.id,
          params["id"],
          socket.assigns.bank_transfer_form_command_key
        )
      )

    socket = __lp_ensure_list_loaded__(socket, params)

    socket =
      case socket.assigns.live_action do
        :show ->
          DocumentEditor.show(socket, params["id"], &load_transfer_detail/2)

        :new ->
          from_account_id = params["from_account_id"]
          to_account_id = params["to_account_id"]

          socket
          |> DocumentEditor.new_form(:selected_transfer, &default_transfer_form_data/1)
          |> assign(:from_account_id, from_account_id)
          |> assign(:to_account_id, to_account_id)

        :edit ->
          load_transfer_for_edit(socket, params["id"])

        :index ->
          socket
          |> DocumentEditor.close_form(:selected_transfer)
      end

    {:noreply, socket}
  end

  @impl true
  defdelegate render(assigns), to: Views

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do:
      ActivityHelpers.open_activity(socket, "bank_transfer", socket.assigns.selected_transfer.id)

  @impl true
  def handle_event("approve_transfer", %{"id" => id}, socket) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    query =
      Ash.Query.new(Backfill.Resources.Finance.BankTransfer)
      |> Ash.Query.load([:from_account, :to_account])

    with {:ok, transfer} <-
           Banking.get_bank_transfer(id, query: query, tenant: tenant.id, actor: actor),
         provenance =
           BankTransferProvenance.lifecycle(
             :approve,
             transfer.id,
             socket.assigns.bank_transfer_action_command_key
           ),
         {:ok, _updated} <-
           BankTransferWorkflow.perform_action(tenant, transfer, :approve,
             actor: actor,
             actor_provenance: provenance,
             quarantine?: false
           ) do
      {:noreply,
       socket
       |> assign(:bank_transfer_action_command_key, Ecto.UUID.generate())
       |> put_flash(:success, "Transfer approved")
       |> load_transfers()
       |> load_transfer_detail(id)}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to approve transfer: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("void_transfer", %{"id" => id}, socket) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    query =
      Ash.Query.new(Backfill.Resources.Finance.BankTransfer)
      |> Ash.Query.load([:from_account, :to_account])

    with {:ok, transfer} <-
           Banking.get_bank_transfer(id, query: query, tenant: tenant.id, actor: actor),
         provenance =
           BankTransferProvenance.lifecycle(
             :void,
             transfer.id,
             socket.assigns.bank_transfer_action_command_key
           ),
         {:ok, _updated} <-
           BankTransferWorkflow.perform_action(tenant, transfer, :void,
             actor: actor,
             actor_provenance: provenance,
             quarantine?: false
           ) do
      {:noreply,
       socket
       |> assign(:bank_transfer_action_command_key, Ecto.UUID.generate())
       |> put_flash(:success, "Transfer voided")
       |> load_transfers()
       |> load_transfer_detail(id)}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to void transfer: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("export_csv", _params, socket) do
    Events.export_csv(socket, fn tenant_id ->
      rows =
        socket
        |> build_export_query()
        |> Ash.read!()
        |> Enum.map(&BankTransferProjectionData.list_row/1)

      ResourceExporter.export_rows(
        "bank_transfers",
        BankTransferProjectionMetadata.csv_headers(),
        rows,
        tenant_id
      )
    end)
  end

  # Filter events
  @impl true
  def handle_event("filter_change", params, socket),
    do: Events.apply_filters(socket, params, @filter_spec, &push_url_params/1)

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1)

  # Form events
  @impl true
  def handle_event("recover", %{"_bank_transfer_form_command" => token} = params, socket) do
    case BankTransferProvenance.verify_form_command(
           token,
           socket.assigns.live_action,
           socket.assigns[:actor],
           socket.assigns.tenant.id,
           socket.assigns[:selected_id]
         ) do
      {:ok, command_key} ->
        transfer_params = Map.get(params, "transfer", %{})

        handle_event(
          "validate",
          params,
          socket
          |> assign(:bank_transfer_form_command_key, command_key)
          |> assign(:bank_transfer_form_command_token, token)
          |> assign(
            :from_account_id,
            Map.get(transfer_params, "from_account_id", socket.assigns.from_account_id)
          )
          |> assign(
            :to_account_id,
            Map.get(transfer_params, "to_account_id", socket.assigns.to_account_id)
          )
        )

      {:error, _reason} ->
        DocumentFormHelpers.reject_form_recovery(socket, "Bank transfer")
    end
  end

  def handle_event("recover", _params, socket) do
    DocumentFormHelpers.reject_form_recovery(socket, "Bank transfer")
  end

  @impl true
  def handle_event("validate", %{"transfer" => params}, socket) do
    form = to_form(params)
    {:noreply, assign(socket, :form, form)}
  end

  @impl true
  def handle_event("save", %{"transfer" => params} = all_params, socket) do
    socket = assign(socket, :submitting, true)
    from_account_id = socket.assigns.from_account_id
    to_account_id = socket.assigns.to_account_id

    cond do
      is_nil(from_account_id) || from_account_id == "" ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Please select a source account")}

      is_nil(to_account_id) || to_account_id == "" ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Please select a destination account")}

      from_account_id == to_account_id ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Cannot transfer to the same account")}

      true ->
        result =
          case socket.assigns.form_mode do
            :new ->
              create_transfer(
                socket.assigns.tenant,
                socket.assigns[:actor],
                params,
                from_account_id,
                to_account_id,
                socket.assigns.bank_transfer_form_command_key
              )

            :edit ->
              update_transfer_form(
                socket.assigns.tenant,
                socket.assigns[:actor],
                socket.assigns.selected_transfer,
                params,
                from_account_id,
                to_account_id,
                socket.assigns.bank_transfer_form_command_key
              )
          end

        DocumentEditor.finish_save(
          socket,
          result,
          all_params["save_action"],
          "Transfer",
          ~p"/transfers",
          &inspect/1
        )
    end
  end

  @impl true
  def handle_info({"from_account_selected", %{id: id}}, socket) do
    {:noreply, assign(socket, :from_account_id, id)}
  end

  @impl true
  def handle_info({"to_account_selected", %{id: id}}, socket) do
    {:noreply, assign(socket, :to_account_id, id)}
  end

  # ============================================================================
  # Data Loading
  # ============================================================================

  defp load_account_options(socket) do
    options =
      AccountOptions.cash_account_options(socket.assigns.tenant.id, socket.assigns[:actor])

    assign(socket, :account_options, options)
  end

  defp build_export_query(socket) do
    Pagination.query(socket, &CashList.bank_transfers/4)
  end

  defp load_transfers(socket) do
    Pagination.load(
      socket,
      build_export_query(socket),
      [transfers: [], grouped_transfers: %{}],
      fn socket, transfers ->
        grouped =
          if socket.assigns.group_by do
            group_records(transfers, socket.assigns.group_by)
          else
            %{}
          end

        socket
        |> assign(:transfers, transfers)
        |> assign(:grouped_transfers, grouped)
      end
    )
  end

  defp load_transfer_detail(socket, transfer_id) do
    tenant = socket.assigns.tenant
    actor = socket.assigns.actor

    with {:ok, transfer} <-
           Banking.get_bank_transfer(transfer_id,
             load: [:from_account, :to_account],
             tenant: tenant.id,
             actor: actor
           ),
         {:ok, detail} <- DocumentDetail.load(transfer.id, tenant.id, actor: actor) do
      socket
      |> DocumentDetail.assign_detail(detail, :selected_transfer, transfer)
      |> assign(
        :page_title,
        "Bank Transfer • #{transfer.transfer_number || truncate_id(transfer.id)}"
      )
      |> assign(
        :transfer_detail_calculation,
        DocumentTotalsSource.persisted_calculation(detail.payload)
      )
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Bank Transfers")
        |> assign(:selected_transfer, nil)
        |> assign(:versions, [])
        |> assign(:related_documents, [])
        |> assign(:activity_timeline, [])
        |> assign(:journal_entries, [])
        |> assign(:transfer_detail_calculation, nil)
    end
  end

  defp load_transfer_for_edit(socket, transfer_id) do
    tenant = socket.assigns.tenant

    case Banking.get_bank_transfer(transfer_id,
           load: [:from_account, :to_account],
           tenant: tenant.id,
           actor: socket.assigns.actor
         ) do
      {:ok, transfer} ->
        form_data = %{
          "transfer_date" =>
            if(transfer.transfer_date, do: Date.to_iso8601(transfer.transfer_date), else: ""),
          "amount" => transfer.amount && Decimal.to_string(transfer.amount),
          "currency" => transfer.currency,
          "memo" => transfer.memo
        }

        socket
        |> DocumentEditor.edit_form(:selected_transfer, transfer, form_data)
        |> assign(:from_account_id, transfer.from_account_id)
        |> assign(:to_account_id, transfer.to_account_id)

      {:error, _} ->
        socket
        |> put_flash(:error, "Transfer not found")
        |> push_navigate(to: ~p"/transfers")
    end
  end

  # ============================================================================
  # Grouping
  # ============================================================================

  defp group_records(records, "status") do
    Enum.group_by(records, fn r -> String.capitalize(to_string(r.status || "unknown")) end)
  end

  defp group_records(records, "from_account_id") do
    Enum.group_by(records, fn r ->
      if r.from_account, do: r.from_account.name, else: "Unknown"
    end)
  end

  defp group_records(records, "to_account_id") do
    Enum.group_by(records, fn r ->
      if r.to_account, do: r.to_account.name, else: "Unknown"
    end)
  end

  defp group_records(records, _), do: %{"All" => records}

  # ============================================================================
  # Bulk Actions
  # ============================================================================

  defp execute_bulk_action(socket, "approve", transfers) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    provenance =
      BankTransferProvenance.bulk(:approve, socket.assigns.bank_transfer_bulk_command_key)

    case BankTransferWorkflow.perform_bulk_action(tenant, transfers, :approve,
           actor: actor,
           actor_provenance: provenance
         ) do
      {:ok, result} ->
        socket
        |> assign(:bank_transfer_bulk_command_key, Ecto.UUID.generate())
        |> put_flash(:success, "Approved #{result.success_count} transfer(s)")
        |> load_transfers()

      {:error, reason} ->
        put_flash(socket, :error, "Failed to approve transfers: #{inspect(reason)}")
    end
  end

  defp execute_bulk_action(socket, "void", transfers) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    provenance = BankTransferProvenance.bulk(:void, socket.assigns.bank_transfer_bulk_command_key)

    case BankTransferWorkflow.perform_bulk_action(tenant, transfers, :void,
           actor: actor,
           actor_provenance: provenance
         ) do
      {:ok, result} ->
        socket
        |> assign(:bank_transfer_bulk_command_key, Ecto.UUID.generate())
        |> put_flash(:success, "Voided #{result.success_count} transfer(s)")
        |> load_transfers()

      {:error, reason} ->
        put_flash(socket, :error, "Failed to void transfers: #{inspect(reason)}")
    end
  end

  defp execute_bulk_action(socket, _action, _transfers), do: socket

  # ============================================================================
  # Form Helpers
  # ============================================================================

  defp default_transfer_form_data(currency) do
    %{
      "transfer_date" => Date.to_iso8601(Date.utc_today()),
      "amount" => "",
      "currency" => currency,
      "memo" => ""
    }
  end

  defp create_transfer(
         tenant,
         actor,
         params,
         from_account_id,
         to_account_id,
         command_key
       ) do
    amount = parse_decimal(params["amount"])
    transfer_date = parse_date(params["transfer_date"])

    payload = %{
      "amount" => if(amount, do: Decimal.to_string(amount)),
      "currency" => params["currency"],
      "transfer_date" => if(transfer_date, do: Date.to_iso8601(transfer_date)),
      "memo" => presence(params["memo"]),
      "from_account_id" => from_account_id,
      "to_account_id" => to_account_id,
      "status" => "draft"
    }

    provenance = BankTransferProvenance.form(:create, nil, command_key)

    case BankTransferWorkflow.process(tenant, payload,
           actor: actor,
           actor_provenance: provenance,
           quarantine?: false
         ) do
      {:ok, %{document_id: id}} ->
        query =
          Ash.Query.new(Backfill.Resources.Finance.BankTransfer)
          |> Ash.Query.load([:from_account, :to_account])

        Banking.get_bank_transfer(id, query: query, tenant: tenant.id, actor: actor)

      {:error, {:invalid_payload, errors, _meta}} ->
        {:error, "Validation failed: #{inspect(errors)}"}

      {:error, {:processing_failed, %{reason: r}}} ->
        {:error, "Processing failed: #{inspect(r)}"}

      {:error, other} ->
        {:error, other}
    end
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp update_transfer_form(
         tenant,
         actor,
         transfer,
         params,
         from_account_id,
         to_account_id,
         command_key
       ) do
    amount = parse_decimal(params["amount"])
    transfer_date = parse_date(params["transfer_date"])

    latest_payload =
      Payloads.fetch_latest_payload(transfer.id, tenant.id, actor)

    payload =
      Params.normalize_update_payload(
        transfer,
        latest_payload,
        %{
          "amount" => if(amount, do: Decimal.to_string(amount)),
          "currency" => params["currency"],
          "transfer_date" => if(transfer_date, do: Date.to_iso8601(transfer_date)),
          "memo" => presence(params["memo"]),
          "from_account_id" => from_account_id,
          "to_account_id" => to_account_id
        }
      )

    provenance = BankTransferProvenance.form(:update, transfer.id, command_key)

    case BankTransferWorkflow.process(tenant, payload,
           actor: actor,
           actor_provenance: provenance,
           quarantine?: false
         ) do
      {:ok, %{document_id: id}} ->
        query =
          Ash.Query.new(Backfill.Resources.Finance.BankTransfer)
          |> Ash.Query.load([:from_account, :to_account])

        Banking.get_bank_transfer(id, query: query, tenant: tenant.id, actor: actor)

      {:error, {:invalid_account_refs, errors}} ->
        {:error, "Validation failed: #{inspect(errors)}"}

      {:error, %Ash.Error.Invalid{} = error} ->
        {:error, Exception.message(error)}

      {:error, other} ->
        {:error, other}
    end
  end
end
