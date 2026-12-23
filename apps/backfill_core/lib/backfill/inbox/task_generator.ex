# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbox.TaskGenerator do
  @moduledoc """
  Generates InboxTask records from various sources.

  This module creates inbox tasks from:
  - Quarantine records (import errors)
  - Uncategorized bank transactions
  - AI clarification requests
  - Failed policy runs (journal entry creation errors)

  Tasks are linked to their source records via `source_type` and `source_id`,
  ensuring we can track resolution back to the original item.
  """

  alias Backfill.DocumentExtractionEvidence
  alias Backfill.Domains.Document
  alias Backfill.Domains.Inbox
  alias Backfill.Errors.UserMessage
  alias Backfill.Quarantine
  alias Backfill.Quarantine.ErrorFormatter
  alias Backfill.Quarantine.Guidance
  alias Backfill.Resources.PolicyRun
  alias Backfill.TaxIdPrivacy

  require Logger

  @doc """
  Creates an inbox task from a quarantine record.

  Returns `{:ok, task}` if created, `{:already_exists, task}` if a task
  already exists for this quarantine record, or `{:error, reason}` on failure.
  """
  def create_from_quarantine(quarantine_record, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id) || quarantine_record.tenant_id
    priority = Keyword.get(opts, :priority, :normal)

    # Check if task already exists for this quarantine record
    case Inbox.get_task_for_source("quarantine_record", quarantine_record.id,
           tenant: tenant_id,
           authorize?: false
         ) do
      {:ok, nil} ->
        create_quarantine_task(quarantine_record, tenant_id, priority)

      {:ok, existing_task} ->
        {:already_exists, existing_task}

      {:error, _} ->
        create_quarantine_task(quarantine_record, tenant_id, priority)
    end
  end

  defp create_quarantine_task(record, tenant_id, priority) do
    details = TaxIdPrivacy.without_identifiers(record.details)
    category = Guidance.category(record.workflow, record.reason)
    workflow_label = humanize_quarantine_subject(record.workflow, details)
    title = "#{category}: #{workflow_label}"

    summary = ErrorFormatter.summary(record.reason, details)
    explanation = Guidance.explanation(record.reason, details)
    description = quarantine_description(record.reason, summary, explanation)

    suggested_action =
      Guidance.suggested_action(record.workflow, record.reason, Quarantine.retryable?(record))

    # Build metadata from quarantine record
    metadata = %{
      "workflow" => record.workflow,
      "reason" => record.reason,
      "category" => category,
      "suggested_action" => suggested_action,
      "details" => details,
      "payload" => TaxIdPrivacy.without_identifiers(record.payload),
      "quarantine_status" => to_string(record.status),
      "import_job_id" => record.import_job_id
    }

    attrs = %{
      tenant_id: tenant_id,
      task_type: :import_error,
      status: :open,
      priority: priority,
      source_type: "quarantine_record",
      source_id: record.id,
      title: title,
      description: description,
      metadata: metadata
    }

    case Inbox.create_task(attrs, tenant: tenant_id, authorize?: false) do
      {:ok, task} ->
        Logger.info("Created inbox task #{task.id} for quarantine record #{record.id}")
        {:ok, task}

      {:error, reason} ->
        Logger.warning(
          "Failed to create inbox task for quarantine #{record.id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  @doc """
  Creates an inbox task from a document extraction result.

  Returns `{:ok, task}` if created, `{:already_exists, task}` if a task
  already exists for this upload, or `{:error, reason}` on failure.
  """
  def create_from_document_extraction(upload, extracted_data, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant_id) || upload.tenant_id
    extraction_evidence = Keyword.get(opts, :extraction_evidence)

    case Inbox.get_task_for_source("upload", upload.id, tenant: tenant_id, authorize?: false) do
      {:ok, nil} ->
        create_document_extraction_task(upload, extracted_data, extraction_evidence, tenant_id)

      {:ok, existing_task} ->
        {:already_exists, existing_task}

      {:error, _} ->
        create_document_extraction_task(upload, extracted_data, extraction_evidence, tenant_id)
    end
  end

  @doc "Refreshes an existing open review task after a successful extraction retry."
  def refresh_document_extraction_task(
        task,
        upload,
        extracted_data,
        extraction_evidence,
        opts \\ []
      ) do
    tenant_id = Keyword.get(opts, :tenant_id) || upload.tenant_id

    if task.tenant_id == tenant_id and task.task_type == :document_review and
         task.source_type == "upload" and
         task.source_id == upload.id and task.status in [:open, :in_progress] do
      attrs = document_extraction_task_attrs(upload, extracted_data, extraction_evidence)

      Inbox.update_task(task, Map.take(attrs, [:title, :description, :metadata]),
        tenant: tenant_id,
        authorize?: false
      )
    else
      {:error, :document_extraction_task_changed}
    end
  end

  defp create_document_extraction_task(upload, extracted_data, extraction_evidence, tenant_id) do
    attrs =
      upload
      |> document_extraction_task_attrs(extracted_data, extraction_evidence)
      |> Map.merge(%{
        tenant_id: tenant_id,
        task_type: :document_review,
        status: :open,
        priority: :normal,
        source_type: "upload",
        source_id: upload.id
      })

    case Inbox.create_task(attrs, tenant: tenant_id, authorize?: false) do
      {:ok, task} ->
        Logger.info("Created inbox task #{task.id} for document upload #{upload.id}")
        {:ok, task}

      {:error, reason} ->
        Logger.warning("Failed to create inbox task for document upload", upload_id: upload.id)

        {:error, reason}
    end
  end

  defp document_extraction_task_attrs(upload, extracted_data, extraction_evidence) do
    document_type = extracted_data["document_type"] || "unknown"
    title = build_document_title(document_type, extracted_data, upload)

    description =
      if extracted_data["extraction_failed"] do
        "Document extraction failed. You can retry or dismiss this task."
      else
        build_document_description(document_type, extracted_data)
      end

    metadata =
      DocumentExtractionEvidence.task_metadata(upload, extracted_data, extraction_evidence)

    %{
      title: title,
      description: description,
      metadata: metadata
    }
  end

  defp build_document_title("invoice", data, _upload) do
    vendor = data["vendor_name"] || "Unknown Vendor"
    number = data["invoice_number"]

    if number do
      "Invoice ##{number} from #{vendor}"
    else
      "Invoice from #{vendor}"
    end
  end

  defp build_document_title("receipt", data, _upload) do
    merchant = data["merchant_name"] || "Unknown Merchant"
    "Receipt from #{merchant}"
  end

  defp build_document_title("bank_statement", data, _upload) do
    account = data["account_name"] || "Bank Account"
    period_end = data["statement_period_end"]

    if period_end do
      "Bank Statement — #{account} ending #{period_end}"
    else
      "Bank Statement — #{account}"
    end
  end

  defp build_document_title(_type, _data, upload) do
    "Document: #{upload.filename}"
  end

  defp build_document_description("invoice", data) do
    amount = data["total_amount"]
    date = data["invoice_date"]
    parts = []
    parts = if amount, do: [format_dollar(amount) | parts], else: parts
    parts = if date, do: ["dated #{date}" | parts], else: parts
    Enum.join(Enum.reverse(parts), " · ")
  end

  defp build_document_description("receipt", data) do
    amount = data["receipt_total"]
    date = data["receipt_date"]
    parts = []
    parts = if amount, do: [format_dollar(amount) | parts], else: parts
    parts = if date, do: ["dated #{date}" | parts], else: parts
    Enum.join(Enum.reverse(parts), " · ")
  end

  defp build_document_description("bank_statement", data) do
    txn_count = length(data["transactions"] || [])
    ending = data["ending_balance"]
    parts = []
    parts = if txn_count > 0, do: ["#{txn_count} transactions" | parts], else: parts
    parts = if ending, do: ["ending balance #{format_dollar(ending)}" | parts], else: parts
    Enum.join(Enum.reverse(parts), " · ")
  end

  defp build_document_description(_type, _data), do: ""

  defp format_dollar(amount) when is_float(amount) do
    "$#{:erlang.float_to_binary(amount, decimals: 2)}"
  end

  defp format_dollar(amount) when is_integer(amount) do
    "$#{amount}.00"
  end

  defp format_dollar(amount) when is_binary(amount) do
    case Float.parse(amount) do
      {f, _} -> format_dollar(f)
      :error -> "$#{amount}"
    end
  end

  defp format_dollar(amount), do: "$#{amount}"

  @doc """
  Creates an inbox task from a failed policy run.

  Returns `{:ok, task}` if created, `{:already_exists, task}` if a task
  already exists for this policy run, or `{:error, reason}` on failure.
  """
  def create_from_policy_run(run, opts \\ [])

  def create_from_policy_run(%PolicyRun{} = run, opts) do
    # Check status flexibly (handles both atom and string)
    if failed_status?(run.status) do
      tenant_id = Keyword.get(opts, :tenant_id) || run.tenant_id
      priority = Keyword.get(opts, :priority, :high)

      # Check if task already exists for this policy run
      case Inbox.get_task_for_source("policy_run", run.id, tenant: tenant_id, authorize?: false) do
        {:ok, nil} ->
          create_policy_run_task(run, tenant_id, priority)

        {:ok, existing_task} ->
          {:already_exists, existing_task}

        {:error, _} ->
          create_policy_run_task(run, tenant_id, priority)
      end
    else
      Logger.debug(
        "Skipping inbox task for policy run #{run.id} with status: #{inspect(run.status)}"
      )

      {:error, :not_failed}
    end
  end

  defp failed_status?(:failed), do: true
  defp failed_status?("failed"), do: true
  defp failed_status?(_), do: false

  defp create_policy_run_task(run, tenant_id, priority) do
    # Extract meaningful error message
    error_message = format_policy_error(run.error)

    # Build title based on error type
    title = policy_error_title(run.error)

    # Look up document info from the canonical version
    {document_type, document_number} =
      lookup_document_info(run.canonical_document_version_id, tenant_id)

    # Build metadata from policy run
    metadata = %{
      "policy_run_id" => run.id,
      "policy_id" => run.policy_id,
      "document_id" => run.canonical_document_id,
      "version_id" => run.canonical_document_version_id,
      "document_type" => document_type,
      "document_number" => document_number,
      "error" => run.error,
      "posting_mode" => run.posting_mode && to_string(run.posting_mode)
    }

    attrs = %{
      tenant_id: tenant_id,
      task_type: :policy_failure,
      status: :open,
      priority: priority,
      source_type: "policy_run",
      source_id: run.id,
      title: title,
      description: error_message,
      metadata: metadata
    }

    case Inbox.create_task(attrs, tenant: tenant_id, authorize?: false) do
      {:ok, task} ->
        Logger.info("Created inbox task #{task.id} for failed policy run #{run.id}")
        {:ok, task}

      {:error, reason} ->
        Logger.warning("Failed to create inbox task for policy run #{run.id}: #{inspect(reason)}")

        {:error, reason}
    end
  end

  defp lookup_document_info(nil, _tenant_id), do: {nil, nil}

  defp lookup_document_info(version_id, tenant_id) do
    case Document.get_canonical_document_version(version_id, tenant: tenant_id, authorize?: false) do
      {:ok, version} ->
        doc_number = get_in(version.payload || %{}, ["document_number"])
        {version.document_type, doc_number}

      _ ->
        {nil, nil}
    end
  rescue
    _ -> {nil, nil}
  end

  defp format_policy_error(nil), do: "Unknown error occurred during journal entry creation"

  defp format_policy_error(%{"type" => "Ash.Error.Changes.Required", "field" => field}) do
    "Missing required field: #{field}"
  end

  defp format_policy_error(%{"type" => type, "message" => message})
       when is_binary(type) and is_binary(message) do
    UserMessage.sanitize(message)
  end

  defp format_policy_error(%{"message" => message}) when is_binary(message) do
    UserMessage.sanitize(message)
  end

  defp format_policy_error(%{type: :period_closed, reason: reason}) when is_binary(reason) do
    reason
  end

  defp format_policy_error(%{"type" => "period_closed", "reason" => reason})
       when is_binary(reason) do
    reason
  end

  defp format_policy_error(%{type: :dimension_validation, errors: errors}) when is_list(errors) do
    error_text =
      errors
      |> Enum.map(fn %{line: line, error: error} -> "Line #{line}: #{error}" end)
      |> Enum.take(3)
      |> Enum.join("; ")

    "Dimension validation failed: #{error_text}"
  end

  defp format_policy_error(error) when is_map(error) do
    case Map.get(error, "message") || Map.get(error, :message) do
      msg when is_binary(msg) -> UserMessage.sanitize(msg)
      _ -> UserMessage.sanitize(error)
    end
  end

  defp format_policy_error(error) when is_binary(error), do: UserMessage.sanitize(error)
  defp format_policy_error(error), do: UserMessage.sanitize(error)

  defp policy_error_title(nil), do: "Journal Entry Failed"

  defp policy_error_title(%{type: :period_closed}), do: "Journal Entry Failed - Period Closed"

  defp policy_error_title(%{"type" => "period_closed"}),
    do: "Journal Entry Failed - Period Closed"

  defp policy_error_title(%{type: :dimension_validation}),
    do: "Journal Entry Failed - Invalid Dimensions"

  defp policy_error_title(%{"type" => "dimension_validation"}),
    do: "Journal Entry Failed - Invalid Dimensions"

  defp policy_error_title(%{"type" => "Ash.Error.Changes.Required"}),
    do: "Journal Entry Failed - Missing Data"

  defp policy_error_title(%{"type" => type}) when is_binary(type) do
    # Extract short type name
    short_type =
      type
      |> String.split(".")
      |> List.last()
      |> String.replace(~r/([A-Z])/, " \\1")
      |> String.trim()

    "Journal Entry Failed - #{short_type}"
  end

  defp policy_error_title(_), do: "Journal Entry Failed"

  @doc """
  Syncs inbox tasks with open quarantine records for a tenant.

  Creates tasks for any quarantine records that don't already have one.
  Returns `{:ok, %{created: count, skipped: count}}`.
  """
  def sync_quarantine_tasks(tenant_id) do
    # Get all open/investigating quarantine records
    records =
      Quarantine.list(tenant_id: tenant_id, status: :open) ++
        Quarantine.list(tenant_id: tenant_id, status: :investigating)

    results =
      Enum.map(records, fn record ->
        case create_from_quarantine(record, tenant_id: tenant_id) do
          {:ok, _task} -> :created
          {:already_exists, _task} -> :skipped
          {:error, _} -> :error
        end
      end)

    created = Enum.count(results, &(&1 == :created))
    skipped = Enum.count(results, &(&1 == :skipped))
    errors = Enum.count(results, &(&1 == :error))

    Logger.info(
      "Synced quarantine tasks for tenant #{tenant_id}: created=#{created}, skipped=#{skipped}, errors=#{errors}"
    )

    {:ok, %{created: created, skipped: skipped, errors: errors}}
  end

  # Helpers

  defp quarantine_description(reason, summary, explanation) do
    if reason_fallback_summary?(reason, summary) do
      join_sentences(summary, explanation)
    else
      summary
    end
  end

  defp reason_fallback_summary?(reason, summary) do
    summary == ErrorFormatter.summary(reason, %{})
  end

  defp join_sentences(summary, explanation) do
    cond do
      summary in [nil, ""] ->
        explanation

      explanation in [nil, ""] ->
        summary

      String.ends_with?(summary, [".", "!", "?"]) ->
        "#{summary} #{explanation}"

      true ->
        "#{summary}. #{explanation}"
    end
  end

  defp humanize_quarantine_subject("extension_event", details) do
    case detail_value(details, :extension_key) || detail_value(details, :event_key) do
      value when is_binary(value) and value != "" -> value
      _ -> "Extension event"
    end
  end

  defp humanize_quarantine_subject(workflow, _details) when is_binary(workflow) do
    case String.split(workflow, ".", parts: 2) do
      ["policy_engine", document_type] ->
        humanize_document_type(document_type)

      ["inbound", document_type] ->
        humanize_document_type(document_type)

      ["import", stream] ->
        humanize_document_type(stream)

      [provider, document_type] ->
        "#{humanize_document_type(provider)} #{humanize_document_type(document_type)}"

      _ ->
        humanize_workflow(workflow)
    end
  end

  defp humanize_quarantine_subject(_workflow, _details), do: "Unknown"

  defp detail_value(details, key) when is_map(details) do
    Map.get(details, key) || Map.get(details, Atom.to_string(key))
  end

  defp detail_value(_details, _key), do: nil

  defp humanize_document_type(value) when is_binary(value) do
    value
    |> String.replace("_", " ")
    |> String.split(" ", trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp humanize_document_type(value), do: inspect(value)

  defp humanize_workflow(nil), do: "Unknown"

  defp humanize_workflow(workflow) when is_binary(workflow) do
    workflow
    |> String.split(".")
    |> Enum.map_join(" ", &humanize_document_type/1)
  end
end
