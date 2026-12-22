# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.CsvExportDownloadController do
  use BackfillWeb, :controller

  alias Backfill.Connectors.Csv.Exports
  alias Backfill.Contracts.Surface.{CustomerProjectionMetadata, VendorProjectionMetadata}
  alias Backfill.Csv.ExportFile
  alias Backfill.Ledger.Reports.Export, as: ReportExport
  alias Backfill.TokenSalts
  alias BackfillWeb.DownloadHeaders
  alias BackfillWeb.ExportPath

  @max_age_seconds 60 * 10

  # The signed token scopes the export. ExportFile and ExportPath enforce the storage root.
  # content_type_for/1 returns one of two hard-coded MIME types.
  # sobelow_skip ["Traversal.SendFile", "XSS.ContentType"]
  def show(conn, %{"export_id" => export_id, "token" => token}) do
    with :ok <- validate_uuid(export_id),
         {:ok, token_data} <-
           Phoenix.Token.verify(BackfillWeb.Endpoint, csv_token_salt(), token,
             max_age: @max_age_seconds
           ),
         :ok <- validate_export_id(token_data, export_id),
         requested_path when is_binary(requested_path) <- find_export_file(token_data, export_id),
         {:ok, path} <- ExportPath.validate_existing_file(requested_path),
         true <- Path.basename(path) == Path.basename(requested_path),
         {:ok, file_path} <- csv_download_path(path, token_data.tenant_id, export_id) do
      filename = Path.basename(file_path)

      conn
      |> delete_resp_header("x-frame-options")
      |> put_resp_header("connection", "close")
      |> put_resp_content_type(content_type_for(filename))
      |> put_resp_header(
        "content-disposition",
        DownloadHeaders.content_disposition("attachment", filename)
      )
      |> send_file(200, file_path)
    else
      false ->
        conn
        |> put_status(:not_found)
        |> text("export not ready")

      nil ->
        conn
        |> put_status(:not_found)
        |> text("export not found")

      :not_found ->
        conn
        |> put_status(:not_found)
        |> text("export not ready")

      {:outdated_directory_export, directory} ->
        conn |> put_status(:gone) |> text("Please export the #{directory} list again.")

      {:error, _reason} ->
        conn
        |> put_status(:forbidden)
        |> text("invalid token")
    end
  end

  def show(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> text("missing token")
  end

  def sign_token!(tenant_id, export_id) when is_binary(tenant_id) and is_binary(export_id) do
    Phoenix.Token.sign(BackfillWeb.Endpoint, csv_token_salt(), %{
      tenant_id: tenant_id,
      export_id: export_id
    })
  end

  def sign_token!(tenant_id, export_id, file_name)
      when is_binary(tenant_id) and is_binary(export_id) and is_binary(file_name) do
    Phoenix.Token.sign(BackfillWeb.Endpoint, csv_token_salt(), %{
      tenant_id: tenant_id,
      export_id: export_id,
      file_name: file_name
    })
  end

  def download_url(tenant_id, export_id) when is_binary(tenant_id) and is_binary(export_id) do
    token = sign_token!(tenant_id, export_id)
    ~p"/downloads/csv_exports/#{export_id}?token=#{token}"
  end

  def download_url(tenant_id, export_id, file_name)
      when is_binary(tenant_id) and is_binary(export_id) and is_binary(file_name) do
    token = sign_token!(tenant_id, export_id, file_name)
    ~p"/downloads/csv_exports/#{export_id}?token=#{token}"
  end

  # PDF Export Support

  # The signed token scopes the export and ExportPath enforces the storage root.
  # sobelow_skip ["Traversal.SendFile"]
  def show_pdf(conn, %{"export_id" => export_id, "token" => token}) do
    with :ok <- validate_uuid(export_id),
         {:ok, token_data} <-
           Phoenix.Token.verify(BackfillWeb.Endpoint, pdf_token_salt(), token,
             max_age: @max_age_seconds
           ),
         :ok <- validate_export_id(token_data, export_id),
         file_path when is_binary(file_path) <- find_pdf_export_file(token_data, export_id),
         {:ok, file_path} <- ExportPath.validate_existing_file(file_path) do
      filename = Map.get(token_data, :download_name, Path.basename(file_path))

      conn
      |> put_resp_header("connection", "close")
      |> put_resp_content_type("application/pdf")
      |> put_resp_header(
        "content-disposition",
        DownloadHeaders.content_disposition("attachment", filename)
      )
      |> send_file(200, file_path)
    else
      false ->
        conn
        |> put_status(:not_found)
        |> text("export not ready")

      nil ->
        conn
        |> put_status(:not_found)
        |> text("export not found")

      :not_found ->
        conn
        |> put_status(:not_found)
        |> text("export not ready")

      {:error, _reason} ->
        conn
        |> put_status(:forbidden)
        |> text("invalid token")
    end
  end

  def show_pdf(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> text("missing token")
  end

  def sign_pdf_token!(tenant_id, export_id, file_name, download_name \\ nil)
      when is_binary(tenant_id) and is_binary(export_id) and is_binary(file_name) do
    Phoenix.Token.sign(BackfillWeb.Endpoint, pdf_token_salt(), %{
      download_name: download_name || file_name,
      tenant_id: tenant_id,
      export_id: export_id,
      file_name: file_name
    })
  end

  def pdf_download_url(tenant_id, export_id, file_name, download_name \\ nil)
      when is_binary(tenant_id) and is_binary(export_id) and is_binary(file_name) do
    token = sign_pdf_token!(tenant_id, export_id, file_name, download_name)
    ~p"/downloads/pdf_exports/#{export_id}?token=#{token}"
  end

  defp find_pdf_export_file(%{tenant_id: tenant_id, file_name: file_name}, export_id)
       when is_binary(file_name) do
    ReportExport.pdf_file_path_for_export(tenant_id, export_id, file_name: file_name)
  end

  defp find_pdf_export_file(%{tenant_id: tenant_id}, export_id) do
    ReportExport.pdf_file_path_for_export(tenant_id, export_id)
  end

  defp validate_uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, _} -> :ok
      :error -> {:error, "invalid UUID"}
    end
  end

  defp validate_uuid(_), do: {:error, "invalid UUID"}

  # Validate that the export_id in the URL matches the one in the token
  defp validate_export_id(%{export_id: token_export_id}, url_export_id) do
    if token_export_id == url_export_id do
      :ok
    else
      {:error, :export_id_mismatch}
    end
  end

  # A still-valid link or a job from an older release can point to a directory
  # file with private columns. Resolve it by signed tenant and exact filename.
  defp csv_download_path(path, tenant_id, export_id) do
    customers = "customers_#{export_id}.csv"
    vendors = "vendors_#{export_id}.csv"

    case Path.basename(path) do
      ^customers ->
        directory_path(tenant_id, customers, :customer, CustomerProjectionMetadata.csv_headers())

      ^vendors ->
        directory_path(tenant_id, vendors, :vendor, VendorProjectionMetadata.csv_headers())

      _ ->
        {:ok, path}
    end
  end

  defp directory_path(tenant_id, name, directory, headers) do
    case ExportFile.resolve_with_header(tenant_id, name, headers) do
      {:error, :invalid_header} -> {:outdated_directory_export, directory}
      result -> result
    end
  end

  # Find export file - supports both journal entry exports and report exports
  # Token may include file_name for report exports
  defp find_export_file(%{tenant_id: tenant_id, file_name: file_name}, export_id)
       when is_binary(file_name) do
    # Report exports include the file_name in the token
    ReportExport.file_path_for_export(tenant_id, export_id, file_name: file_name)
  end

  defp find_export_file(%{tenant_id: tenant_id}, export_id) do
    # First try journal entry exports (legacy pattern)
    case Exports.find_existing_file_path(tenant_id, export_id) do
      nil -> find_report_export(tenant_id, export_id)
      path -> path
    end
  end

  defp find_report_export(tenant_id, export_id) do
    case ReportExport.file_path_for_export(tenant_id, export_id) do
      nil -> nil
      path -> if File.exists?(path), do: path
    end
  end

  defp content_type_for(filename) do
    case Path.extname(filename) do
      ".pdf" -> "application/pdf"
      _ -> "text/csv"
    end
  end

  defp csv_token_salt, do: TokenSalts.salt!(:csv_export_download)
  defp pdf_token_salt, do: TokenSalts.salt!(:pdf_export_download)
end
