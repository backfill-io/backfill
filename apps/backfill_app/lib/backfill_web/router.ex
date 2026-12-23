# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Router do
  use BackfillWeb, :router

  import Phoenix.LiveDashboard.Router
  import Oban.Web.Router

  # Escaped newlines keep the policy on a single HTTP header line.
  @browser_headers %{
    "content-security-policy" => """
    default-src 'self'; \
    script-src 'self' https://js.stripe.com https://*.js.stripe.com; \
    style-src 'self' 'unsafe-inline'; \
    img-src 'self' data:; \
    font-src 'self'; \
    connect-src 'self' https://api.stripe.com; \
    frame-src 'self' https://js.stripe.com https://*.js.stripe.com https://hooks.stripe.com; \
    form-action 'self'; \
    object-src 'none'; \
    base-uri 'self'\
    """,
    "x-frame-options" => "DENY"
  }

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(BackfillWeb.Plugs.SanitizeLogging)
    plug(:put_root_layout, html: {BackfillWeb.Layouts, :root})
    plug(:protect_from_forgery)

    plug(:put_secure_browser_headers, @browser_headers)

    plug(:put_script_nonce)
    plug(Sentry.Plug.LiveViewContext)

    # Native auth - validates session and sets current_user/tenant_id
    plug(BackfillWeb.Plugs.UserAuth)
    plug(BackfillWeb.Plugs.TenantSetter)
  end

  pipeline :api do
    plug(:accepts, ["json"])
  end

  pipeline :operator_session do
    plug(BackfillWeb.Plugs.SanitizeLogging)
  end

  pipeline :operator_auth do
    plug(BackfillWeb.Plugs.SanitizeLogging)
    plug(BackfillWeb.Plugs.OperatorAuth)
  end

  pipeline :api_auth do
    plug(BackfillWeb.Plugs.SanitizeLogging)

    if Application.compile_env(:backfill_core, :environment) != :test do
      plug(BackfillWeb.Plugs.RateLimit,
        max: 120,
        window_ms: 60_000,
        bucket: "api:pre_auth",
        pool: :api_pre_auth
      )
    end

    plug(BackfillWeb.Plugs.ApiAuth)

    if Application.compile_env(:backfill_core, :environment) != :test do
      plug(BackfillWeb.Plugs.RateLimit,
        max: 600,
        window_ms: 60_000,
        key_by: :api_client,
        bucket: "api:authenticated",
        pool: :api_client
      )
    end

    plug(BackfillWeb.Plugs.ValidatePaginationParams)
    # Idempotency runs in each controller after its action-specific scope checks.
  end

  # UploadAuth checks CSRF on session-authenticated writes and handles API tokens separately.
  # sobelow_skip ["Config.CSRF"]
  pipeline :upload_api do
    plug(:accepts, ["json"])
    plug(:fetch_session)
    plug(BackfillWeb.Plugs.SanitizeLogging)
    plug(BackfillWeb.Plugs.UserAuth)
    plug(BackfillWeb.Plugs.TenantSetter)
    plug(BackfillWeb.Plugs.UploadAuth)
  end

  pipeline :webhook do
    plug(:accepts, ["json"])
    plug(BackfillWeb.Plugs.ApiAuth)
  end

  # Only GET routes use this pipeline. Download controllers verify signed tokens.
  # Uses SAMEORIGIN so PDFs can be previewed inline via the browser's native viewer.
  # sobelow_skip ["Config.CSRF"]
  pipeline :browser_downloads do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(BackfillWeb.Plugs.SanitizeLogging)

    plug(:put_secure_browser_headers, %{
      "content-security-policy" =>
        "default-src 'none'; connect-src 'self'; frame-ancestors 'self'",
      "x-frame-options" => "SAMEORIGIN"
    })
  end

  # Minimal browser pipeline for public pages (no auth)
  pipeline :browser_minimal do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {BackfillWeb.Layouts, :pay_root})
    plug(:protect_from_forgery)

    plug(:put_secure_browser_headers, @browser_headers)

    plug(Sentry.Plug.LiveViewContext)
  end

  # Lightweight pipeline for public documentation pages (no auth, no session)
  pipeline :docs_browser do
    plug(:accepts, ["html"])

    plug(:put_secure_browser_headers, @browser_headers)
  end

  # Requires authenticated user (use after :browser pipeline)
  pipeline :require_auth do
    plug(BackfillWeb.Plugs.RequireUserAuth)
  end

  # Requires system admin (use after :require_auth)
  pipeline :require_system_admin do
    plug(BackfillWeb.Plugs.RequireSystemAdmin)
  end

  # Tighter bucket for expensive synchronous report generation/export routes.
  pipeline :api_report_rate_limit do
    if Application.compile_env(:backfill_core, :environment) != :test do
      plug(BackfillWeb.Plugs.RateLimit,
        max: 60,
        window_ms: 60_000,
        key_by: :api_client,
        bucket: "api:reports",
        pool: :api_client
      )
    end
  end

  # Rate limiting for auth endpoints (10 req/min per IP)
  pipeline :rate_limit_auth do
    plug(BackfillWeb.Plugs.RateLimit, max: 10, window_ms: 60_000, bucket: "browser:auth")
  end

  pipeline :store_auth_return_to do
    plug(BackfillWeb.Plugs.StoreAuthReturnTo)
  end

  # Clears root layout so third-party dashboards (Oban Web, LiveDashboard)
  # use their own layouts and the 403 page doesn't trigger sticky LiveViews.
  pipeline :no_app_layout do
    plug(:put_root_layout, false)
  end

  # Health check endpoints (no authentication required)
  scope "/", BackfillWeb do
    pipe_through(:api)

    get("/health", HealthController, :health)
    get("/ready", HealthController, :ready)
  end

  # OpenAPI spec (public, no auth)
  scope "/", BackfillWeb.Api, as: :api do
    pipe_through(:api)

    get("/openapi.json", OpenAPIController, :spec)
  end

  # API documentation pages (public, no auth)
  scope "/docs", BackfillWeb do
    pipe_through(:docs_browser)

    get("/api", DocsController, :index)
  end

  # Public signed-token email unsubscribe endpoint. This intentionally does not
  # use the authenticated LiveView session because email clients hit it directly.
  scope "/email", BackfillWeb do
    pipe_through(:docs_browser)

    get("/unsubscribe", EmailUnsubscribeController, :show)
    post("/unsubscribe", EmailUnsubscribeController, :create)
  end

  # Public authentication routes (native Phoenix)
  scope "/", BackfillWeb do
    pipe_through([:browser])

    if Application.compile_env(:backfill_core, :environment) == :test do
      get("/__test__/session", TestSessionController, :create)
    end

    get("/sign-up", UserSessionController, :signup_disabled)
    get("/sign-up/complete", UserSessionController, :signup_disabled)

    scope "/" do
      pipe_through(:store_auth_return_to)

      live_session :public_auth,
        on_mount: [{BackfillWeb.Live.UserAuthHooks, :redirect_if_authenticated}] do
        live("/log-in", LoginLive, :new)
        live("/two-factor", TwoFactorLive, :new)
      end
    end

    live_session :password_recovery do
      live("/reset-password", PasswordResetLive, :new)
      live("/reset-password/:token", PasswordResetLive, :edit)
    end

    # Native password and MFA endpoints — rate limited per IP
    scope "/" do
      pipe_through(:rate_limit_auth)

      post("/two-factor", UserSessionController, :verify_mfa)
      post("/log-in", UserSessionController, :create)
      post("/reset-password", UserSessionController, :request_reset)
      post("/reset-password/:token", UserSessionController, :reset_password)
      delete("/log-out", UserSessionController, :delete)
    end
  end

  ## Protected app routes - require native authentication
  scope "/", BackfillWeb do
    pipe_through([:browser])

    # Root redirect
    get("/", PageController, :redirect_to_default)

    # LiveView routes with native authentication
    live_session :authenticated,
      session: {BackfillWeb.AuthReturnTo, :live_session, []},
      on_mount: [
        Sentry.LiveViewHook,
        {BackfillWeb.Live.UserAuthHooks, :require_auth},
        {BackfillWeb.Live.ScopeContext, :inject_scope},
        {BackfillWeb.Live.NavVisibilityHook, :check_visibility}
      ] do
      live("/onboarding", OnboardingLive, :index)
      live("/onboarding/:step", OnboardingLive, :step)
      live("/dashboard", DashboardLive, :index)
      live("/assistant/review/:id", InboxLive, :proposal)
      live("/connectors", ConnectorLive, :index)
      live("/connectors/catalog", ConnectorCatalogLive, :tenant)
      live("/connectors/diagnostics/:id", ConnectorDiagnosticsLive, :show)
      live("/connectors/:id/edit", ConnectorSetupLive, :edit)
      live("/connectors/configure/:connector", ConnectorSetupLive, :new)
      live("/imports", ImportJobHistoryLive, :index)
      live("/imports/:job_id", ImportJobHistoryLive, :show)
      live("/files", FilesLive, :index)
      live("/files/:id", FilesLive, :show)

      live("/destinations", DestinationConfigLive, :index)
      live("/ledger-ci/preview", LedgerCIPreviewLive, :index)

      live(
        "/destinations/:destination_id/mappings",
        DestinationMappingsLive,
        :edit
      )

      # Canonical Record Pages
      live("/invoices", Canonical.InvoiceLive, :index)
      live("/invoices/new", Canonical.InvoiceFormLive, :new)
      live("/invoices/:id", Canonical.InvoiceLive, :show)
      live("/invoices/:id/edit", Canonical.InvoiceFormLive, :edit)

      live("/customers", Canonical.CustomerLive, :index)
      live("/customers/new", Canonical.CustomerLive, :new)
      live("/customers/:id", Canonical.CustomerLive, :show)
      live("/customers/:id/edit", Canonical.CustomerLive, :edit)

      live("/vendors", Canonical.VendorLive, :index)
      live("/vendors/new", Canonical.VendorLive, :new)
      live("/vendors/:id", Canonical.VendorLive, :show)
      live("/vendors/:id/edit", Canonical.VendorLive, :edit)

      live("/payments", Canonical.PaymentLive, :index)
      live("/payments/new", Canonical.PaymentLive, :new)
      live("/payments/:id", Canonical.PaymentLive, :show)
      live("/payments/:id/edit", Canonical.PaymentLive, :edit)

      live("/payouts", Canonical.PayoutLive, :index)
      live("/payouts/:id", Canonical.PayoutLive, :show)

      live("/expenses", Canonical.ExpenseLive, :index)
      live("/expenses/new", Canonical.ExpenseLive, :new)
      live("/expenses/:id", Canonical.ExpenseLive, :show)
      live("/expenses/:id/edit", Canonical.ExpenseLive, :edit)

      live("/sales-receipts", Canonical.SalesReceiptLive, :index)
      live("/sales-receipts/new", Canonical.SalesReceiptLive, :new)
      live("/sales-receipts/:id", Canonical.SalesReceiptLive, :show)
      live("/sales-receipts/:id/edit", Canonical.SalesReceiptLive, :edit)

      live("/quotes", Canonical.QuoteLive, :index)
      live("/quotes/new", Canonical.QuoteLive, :new)
      live("/quotes/:id", Canonical.QuoteLive, :show)
      live("/quotes/:id/edit", Canonical.QuoteLive, :edit)

      live("/sales-orders", Canonical.SalesOrderLive, :index)
      live("/sales-orders/new", Canonical.SalesOrderLive, :new)
      live("/sales-orders/:id", Canonical.SalesOrderLive, :show)
      live("/sales-orders/:id/edit", Canonical.SalesOrderLive, :edit)

      live("/credit-memos", Canonical.CreditMemoLive, :index)
      live("/credit-memos/new", Canonical.CreditMemoLive, :new)
      live("/credit-memos/:id", Canonical.CreditMemoLive, :show)
      live("/credit-memos/:id/edit", Canonical.CreditMemoLive, :edit)
      live("/credit-memos/:id/apply", Canonical.ApplyCreditLive, :apply)

      live("/refund-receipts", Canonical.RefundReceiptLive, :index)
      live("/refund-receipts/new", Canonical.RefundReceiptLive, :new)
      live("/refund-receipts/:id", Canonical.RefundReceiptLive, :show)
      live("/refund-receipts/:id/edit", Canonical.RefundReceiptLive, :edit)

      live("/deposits", Canonical.DepositLive, :index)
      live("/deposits/new", Canonical.DepositLive, :new)
      live("/deposits/:id", Canonical.DepositLive, :show)
      live("/deposits/:id/edit", Canonical.DepositLive, :edit)

      live("/transfers", Canonical.BankTransferLive, :index)
      live("/transfers/new", Canonical.BankTransferLive, :new)
      live("/transfers/:id", Canonical.BankTransferLive, :show)
      live("/transfers/:id/edit", Canonical.BankTransferLive, :edit)

      live("/vendor-bills", Canonical.VendorBillLive, :index)
      live("/vendor-bills/new", Canonical.VendorBillLive, :new)
      live("/vendor-bills/:id", Canonical.VendorBillLive, :show)
      live("/vendor-bills/:id/edit", Canonical.VendorBillLive, :edit)

      live("/purchase-orders", Canonical.PurchaseOrderLive, :index)
      live("/purchase-orders/new", Canonical.PurchaseOrderLive, :new)
      live("/purchase-orders/:id", Canonical.PurchaseOrderLive, :show)
      live("/purchase-orders/:id/edit", Canonical.PurchaseOrderLive, :edit)

      live("/bill-payments", Canonical.BillPaymentLive, :index)
      live("/bill-payments/new", Canonical.BillPaymentLive, :new)
      live("/bill-payments/:id", Canonical.BillPaymentLive, :show)
      live("/recurring-templates", RecurringTemplatesLive, :index)

      live("/vendor-credits", Canonical.VendorCreditLive, :index)
      live("/vendor-credits/new", Canonical.VendorCreditLive, :new)
      live("/vendor-credits/:id", Canonical.VendorCreditLive, :show)
      live("/vendor-credits/:id/edit", Canonical.VendorCreditLive, :edit)
      live("/vendor-credits/:id/apply", Canonical.ApplyVendorCreditLive, :apply)

      live("/items", Canonical.ItemLive, :index)
      live("/items/new", Canonical.ItemLive, :new)
      live("/items/:id", Canonical.ItemLive, :show)
      live("/items/:id/edit", Canonical.ItemLive, :edit)

      live("/inbox", InboxLive, :index)
      live("/inbox/:id", InboxLive, :show)
      live("/inbox/proposals/:id", InboxLive, :proposal)

      live("/ledger", LedgerExplorerLive, :index)
      live("/ledger/entries/new", LedgerExplorerLive, :new)
      live("/ledger/entries/:id", LedgerExplorerLive, :show)
      live("/ledger/entries/:id/edit", LedgerExplorerLive, :edit)
      live("/ledger/entries/:id/duplicate", LedgerExplorerLive, :duplicate)
      live("/ledger/trial-balance", LedgerExplorerLive, :trial_balance)
      live("/ledger/trial-balance/:account_id", LedgerExplorerLive, :trial_balance_account)
      live("/ledger/accounts", ChartOfAccountsLive, :index)
      live("/ledger/accounts/new", ChartOfAccountsLive, :new)
      live("/ledger/accounts/:id/edit", ChartOfAccountsLive, :edit)
      live("/ledger/accounts/:id", AccountRegisterLive, :index)
      live("/ledger/accounts/:id/entries/:entry_id", AccountRegisterLive, :show_entry)

      live("/reports", ReportsLive.Index, :index)
      live("/reports/profit-and-loss", ReportsLive.ProfitAndLoss, :index)
      live("/reports/profit-and-loss-by-class", ReportsLive.ProfitAndLossByClass, :index)

      live(
        "/reports/profit-and-loss-by-location",
        ReportsLive.ProfitAndLossByLocation,
        :index
      )

      live("/reports/balance-sheet", ReportsLive.BalanceSheet, :index)
      live("/reports/cash-flow", ReportsLive.CashFlow, :index)
      live("/reports/ar-aging", ReportsLive.ArAging, :index)
      live("/reports/ap-aging", ReportsLive.ApAging, :index)
      live("/reports/sales-tax-liability", ReportsLive.SalesTaxLiability, :index)
      live("/reports/form-1099", ReportsLive.Form1099, :index)
      live("/reports/revenue-collection", ReportsLive.RevenueCollection, :index)
      live("/reports/revenue-by-customer", ReportsLive.RevenueByCustomer, :index)
      live("/reports/revenue-by-product", ReportsLive.RevenueByProduct, :index)
      live("/reports/reconciliation", ReportsLive.ReconciliationIndex, :index)
      live("/reports/reconciliation/:id", ReportsLive.Reconciliation, :show)

      # Bank Transactions / Financial Connections
      live("/banking", BankAccountsLive, :index)
      live("/banking/rules", BankTransactionRuleLive, :index)
      live("/banking/rules/new", BankTransactionRuleLive, :new)
      live("/banking/rules/:id/edit", BankTransactionRuleLive, :edit)
      live("/banking/:account_id", BankAccountsLive, :show_account)
      live("/banking/:account_id/transactions/:txn_id", BankAccountsLive, :show_transaction)
      live("/banking/:account_id/edit", BankAccountFormLive, :edit)

      # Dimensions — classes and locations (tabbed)
      live("/dimensions", ClassesLive, :index)
      live("/dimensions/new", ClassesLive, :new)
      live("/dimensions/locations", LocationsLive, :index)
      live("/dimensions/locations/new", LocationsLive, :new)
      live("/dimensions/locations/:id/edit", LocationsLive, :edit)
      live("/dimensions/:id/edit", ClassesLive, :edit)

      live("/policies", PolicyLibraryLive, :tenant)
      live("/policies/new", PolicyEditorLive, :tenant_new)
      live("/policies/:id/edit", PolicyEditorLive, :tenant_edit)

      # Settings
      live("/settings", SettingsLive, :index)
      live("/settings/:route", SettingsLive, :tab)

      # Audit Log (company-admin-only, enforced in mount)
      live("/audit-log", AuditLogLive, :index)
      live("/audit-log/:id", AuditLogLive, :show)

      # User account settings
      live("/account", AccountSettingsLive, :index)
      live("/notifications", NotificationsLive, :index)

      # Company management
      live("/companies/new", CreateCompanyLive, :new)
    end

    # Company switching (must be outside live_session, uses controller)
    # POST is CSRF-protected by browser pipeline; GET requires a signed token
    pipe_through(:require_auth)
    get("/companies/switch/:tenant_id", CompanySwitchController, :switch_signed)
    post("/companies/switch/:tenant_id", CompanySwitchController, :switch)
  end

  # System Admin - controller routes (for session manipulation like impersonation)
  scope "/admin", BackfillWeb.Admin do
    pipe_through([:browser, :require_auth, :require_system_admin])

    post("/impersonate/:user_id", ImpersonationController, :start)
    delete("/impersonate", ImpersonationController, :stop)
  end

  # System Admin - LiveView routes
  scope "/admin", BackfillWeb.Admin do
    pipe_through([:browser])

    live_session :system_admin,
      session: {BackfillWeb.AuthReturnTo, :live_session, []},
      on_mount: [
        Sentry.LiveViewHook,
        {BackfillWeb.Live.UserAuthHooks, :require_auth},
        {BackfillWeb.Live.AdminAuthHook, :require_system_admin}
      ] do
      live("/", DashboardLive, :index)
      live("/provision", ProvisionLive, :new)
      live("/companies", CompaniesLive, :index)
      live("/companies/:id", CompaniesLive, :show)
      live("/users", UsersLive, :index)
      live("/users/:id", UsersLive, :show)
      live("/feature-flags", FeatureFlagsLive, :index)
      live("/notifications", NotificationsLive, :index)
      live("/notifications/:id", NotificationsLive, :show)
      live("/audit-log", AuditLogLive, :index)
    end
  end

  scope "/", BackfillWeb do
    pipe_through([:browser, :require_auth])

    get(
      "/assistant/evidence/:proposal_id/:upload_id",
      FinancialProposals.EvidenceController,
      :show
    )
  end

  # Operational dashboards retain HTTP authorization and authenticate their
  # macro-generated LiveView sessions on every connection and privileged callback.
  scope "/admin" do
    pipe_through([:browser, :no_app_layout, :require_auth, :require_system_admin])

    oban_dashboard("/oban",
      csp_nonce_assign_key: :csp_nonce,
      on_mount: [
        {BackfillWeb.Live.UserAuthHooks, :require_auth},
        {BackfillWeb.Live.AdminAuthHook, :require_system_admin}
      ]
    )

    live_dashboard("/dashboard",
      csp_nonce_assign_key: :csp_nonce,
      metrics: BackfillWeb.Telemetry,
      ecto_repos: [Backfill.Repo],
      on_mount: [
        {BackfillWeb.Live.UserAuthHooks, :require_auth},
        {BackfillWeb.Live.AdminAuthHook, :require_system_admin}
      ]
    )
  end

  # Swoosh mailbox preview (development only)
  if Application.compile_env(:backfill_app, :dev_routes) do
    scope "/dev" do
      pipe_through(:browser)

      forward("/mailbox", Plug.Swoosh.MailboxPreview)
    end
  end

  scope "/", BackfillWeb.Api, as: :api do
    pipe_through([:upload_api])

    get("/csv_exports/:export_id/download", CsvExportDownloadController, :show)

    # Bank feeds / Financial Connections API
    post("/bank_feeds/fc_session", BankFeedsController, :create_fc_session)
    post("/bank_feeds/fc_accounts_linked", BankFeedsController, :fc_accounts_linked)
  end

  # Public hosted invoice payment pages (no auth required, token-verified)
  scope "/pay", BackfillWeb do
    pipe_through([:browser_minimal])

    get("/:token", InvoicePayController, :show)
    post("/:token/checkout", InvoicePayController, :checkout)
    get("/:token/success", InvoicePayController, :success)
  end

  # Public, token-authenticated download endpoints.
  # Uses browser_downloads pipeline so PDFs can be embedded in iframes for preview.
  scope "/downloads", BackfillWeb do
    pipe_through([:browser_downloads])

    get("/csv_exports/:export_id", CsvExportDownloadController, :show)
    get("/pdf_exports/:export_id", CsvExportDownloadController, :show_pdf)
    get("/attachments", StorageDownloadController, :attachment)
    get("/uploads", StorageDownloadController, :upload)
  end

  scope "/v1/operator", BackfillWeb.Api.Operator do
    pipe_through([:api, :operator_session])

    post("/session", SessionController, :create, log: false)
    delete("/session", SessionController, :delete, log: false)
  end

  scope "/v1/proposal_batches", BackfillWeb.Api.Operator do
    pipe_through([:api, :operator_auth])

    get("/", BatchController, :index, log: false)
    post("/", BatchController, :create, log: false)
    get("/inbox", BatchController, :inbox, log: false)
    get("/:id", BatchController, :show, log: false)
    get("/:id/evidence/:item_id", BatchController, :evidence, log: false)
    post("/:id/changes", BatchController, :changes, log: false)
    post("/:id/preview", BatchController, :preview, log: false)
    post("/:id/execute", BatchController, :execute, log: false)
  end

  scope "/v1", BackfillWeb.Api, as: :api do
    pipe_through([:api, :api_auth])

    get("/access", AccessController, :show, private: %{api_surface: :access}, log: false)
    get("/book", BookController, :show)

    # Outbound webhooks
    get("/webhook_endpoints", WebhookEndpointsController, :index)
    post("/webhook_endpoints", WebhookEndpointsController, :create)
    delete("/webhook_endpoints/:id", WebhookEndpointsController, :delete)

    # Accounts
    get("/accounts", Accounts.Controller, :index)
    post("/accounts", Accounts.Controller, :create)
    post("/accounts/bulk", Accounts.Controller, :bulk_create)
    get("/accounts/:id", Accounts.Controller, :show)
    put("/accounts/:id", Accounts.Controller, :update)

    # Journal Entries
    get("/journal_entries", JournalEntries.Controller, :index)
    post("/journal_entries", JournalEntries.Controller, :create)
    get("/journal_entries/:id", JournalEntries.Controller, :show)
    put("/journal_entries/:id", JournalEntries.Controller, :update)
    delete("/journal_entries/:id", JournalEntries.Controller, :delete)
    post("/journal_entries/:id/confirm", JournalEntries.Controller, :confirm)
    patch("/journal_entries/:id/memo", JournalEntries.Controller, :update_memo)

    # Submitted documents and bank screenshots are private to the review.
    post("/proposals", Proposals.Controller, :create,
      private: %{api_surface: :proposal},
      log: false
    )

    get("/proposals/:id", Proposals.Controller, :show,
      private: %{api_surface: :proposal},
      log: false
    )

    # Invoices
    get("/invoices", Invoices.Controller, :index)
    post("/invoices", Invoices.Controller, :create)
    get("/invoices/:id", Invoices.Controller, :show)
    put("/invoices/:id", Invoices.Controller, :update)
    delete("/invoices/:id", Invoices.Controller, :delete)
    post("/invoices/:id/submit", Invoices.Controller, :submit)
    post("/invoices/:id/post", Invoices.Controller, :post_draft)
    get("/invoices/:id/settlement", Invoices.Controller, :settlement)
    post("/invoices/:id/approve", Invoices.Controller, :approve)
    post("/invoices/:id/reject", Invoices.Controller, :reject)
    post("/invoices/:id/void", Invoices.Controller, :void)
    post("/invoices/:id/mark_paid", Invoices.Controller, :mark_paid)
    post("/invoices/:id/confirm", Invoices.Controller, :confirm)

    # Record attachments (polymorphic across finance record types)
    get("/attachments", Attachments.Controller, :index)
    post("/attachments", Attachments.Controller, :create)
    get("/attachments/:id", Attachments.Controller, :show)
    get("/attachments/:id/download", Attachments.Controller, :download)
    delete("/attachments/:id", Attachments.Controller, :delete)

    # Payments
    get("/payments", Payments.Controller, :index)
    post("/payments", Payments.Controller, :create)
    get("/payments/:id", Payments.Controller, :show)
    post("/payments/:id/confirm", Payments.Controller, :confirm)

    # Bank Accounts
    get("/bank/accounts", BankAccounts.Controller, :index)
    get("/bank/accounts/:id", BankAccounts.Controller, :show)
    post("/bank/accounts/:id/sync", BankAccounts.Controller, :sync)

    # Bank Transactions
    get("/bank/transactions", BankTransactions.Controller, :index)
    get("/bank/transactions/pending", BankTransactions.Controller, :pending)
    get("/bank/transactions/:id", BankTransactions.Controller, :show)
    post("/bank/transactions/:id/categorize", BankTransactions.Controller, :categorize)
    post("/bank/transactions/:id/apply_payment", InvoiceDepositsController, :apply_payment)
    post("/bank/transactions/:id/reconcile", BankTransactions.Controller, :reconcile)
    post("/bank/transactions/:id/unreconcile", BankTransactions.Controller, :unreconcile)
    get("/bank/transactions/:id/matches", BankTransactions.Controller, :matches)
    post("/bank/transactions/batch", BankTransactions.Controller, :batch)

    # Customers
    get("/customers", Customers.Controller, :index)
    post("/customers", Customers.Controller, :create)
    get("/customers/:id", Customers.Controller, :show)
    put("/customers/:id", Customers.Controller, :update)
    delete("/customers/:id", Customers.Controller, :delete)

    # Vendors
    get("/vendors", Vendors.Controller, :index)
    post("/vendors", Vendors.Controller, :create)
    get("/vendors/:id", Vendors.Controller, :show)
    put("/vendors/:id", Vendors.Controller, :update)
    delete("/vendors/:id", Vendors.Controller, :delete)

    # Items
    get("/items", Items.Controller, :index)
    post("/items", Items.Controller, :create)
    get("/items/:id", Items.Controller, :show)
    put("/items/:id", Items.Controller, :update)
    delete("/items/:id", Items.Controller, :delete)

    # Quotes
    get("/quotes", Quotes.Controller, :index)
    post("/quotes", Quotes.Controller, :create)
    get("/quotes/:id", Quotes.Controller, :show)
    put("/quotes/:id", Quotes.Controller, :update)
    delete("/quotes/:id", Quotes.Controller, :delete)

    # Purchase Orders
    get("/purchase_orders", PurchaseOrders.Controller, :index)
    post("/purchase_orders", PurchaseOrders.Controller, :create)
    get("/purchase_orders/:id", PurchaseOrders.Controller, :show)
    put("/purchase_orders/:id", PurchaseOrders.Controller, :update)
    delete("/purchase_orders/:id", PurchaseOrders.Controller, :delete)

    # Vendor Credits
    get("/vendor_credits", VendorCredits.Controller, :index)
    post("/vendor_credits", VendorCredits.Controller, :create)
    get("/vendor_credits/:id", VendorCredits.Controller, :show)
    put("/vendor_credits/:id", VendorCredits.Controller, :update)
    delete("/vendor_credits/:id", VendorCredits.Controller, :delete)

    # Refund Receipts
    get("/refund_receipts", RefundReceipts.Controller, :index)
    post("/refund_receipts", RefundReceipts.Controller, :create)
    get("/refund_receipts/:id", RefundReceipts.Controller, :show)
    put("/refund_receipts/:id", RefundReceipts.Controller, :update)
    delete("/refund_receipts/:id", RefundReceipts.Controller, :delete)

    # Sales Orders
    get("/sales_orders", SalesOrders.Controller, :index)
    post("/sales_orders", SalesOrders.Controller, :create)
    get("/sales_orders/:id", SalesOrders.Controller, :show)
    put("/sales_orders/:id", SalesOrders.Controller, :update)
    delete("/sales_orders/:id", SalesOrders.Controller, :delete)

    # Expenses
    get("/expenses", Expenses.Controller, :index)
    post("/expenses", Expenses.Controller, :create)
    get("/expenses/:id", Expenses.Controller, :show)
    put("/expenses/:id", Expenses.Controller, :update)
    delete("/expenses/:id", Expenses.Controller, :delete)
    post("/expenses/:id/submit", Expenses.Controller, :submit)
    post("/expenses/:id/approve", Expenses.Controller, :approve)
    post("/expenses/:id/reject", Expenses.Controller, :reject)
    post("/expenses/:id/void", Expenses.Controller, :void)

    # Sales Receipts
    get("/sales_receipts", SalesReceipts.Controller, :index)
    post("/sales_receipts", SalesReceipts.Controller, :create)
    get("/sales_receipts/:id", SalesReceipts.Controller, :show)
    put("/sales_receipts/:id", SalesReceipts.Controller, :update)
    delete("/sales_receipts/:id", SalesReceipts.Controller, :delete)
    post("/sales_receipts/:id/submit", SalesReceipts.Controller, :submit)
    post("/sales_receipts/:id/approve", SalesReceipts.Controller, :approve)
    post("/sales_receipts/:id/reject", SalesReceipts.Controller, :reject)
    post("/sales_receipts/:id/void", SalesReceipts.Controller, :void)

    # Vendor Bills
    get("/vendor_bills", VendorBills.Controller, :index)
    post("/vendor_bills", VendorBills.Controller, :create)
    get("/vendor_bills/:id", VendorBills.Controller, :show)
    put("/vendor_bills/:id", VendorBills.Controller, :update)
    delete("/vendor_bills/:id", VendorBills.Controller, :delete)
    post("/vendor_bills/:id/submit", VendorBills.Controller, :submit)
    post("/vendor_bills/:id/approve", VendorBills.Controller, :approve)
    post("/vendor_bills/:id/reject", VendorBills.Controller, :reject)
    post("/vendor_bills/:id/void", VendorBills.Controller, :void)

    # Recurring templates
    get("/recurring_templates", RecurringTemplates.Controller, :index)
    post("/recurring_templates", RecurringTemplates.Controller, :create)

    # Bill Payments
    get("/bill_payments", BillPayments.Controller, :index)
    post("/bill_payments", BillPayments.Controller, :create)
    get("/bill_payments/:id", BillPayments.Controller, :show)
    put("/bill_payments/:id", BillPayments.Controller, :update)
    delete("/bill_payments/:id", BillPayments.Controller, :delete)

    # Bank Transfers
    get("/bank_transfers", BankTransfers.Controller, :index)
    post("/bank_transfers", BankTransfers.Controller, :create)
    get("/bank_transfers/:id", BankTransfers.Controller, :show)
    put("/bank_transfers/:id", BankTransfers.Controller, :update)
    delete("/bank_transfers/:id", BankTransfers.Controller, :delete)

    # Deposits
    get("/deposits", Deposits.Controller, :index)
    post("/deposits", Deposits.Controller, :create)
    get("/deposits/:id", Deposits.Controller, :show)
    put("/deposits/:id", Deposits.Controller, :update)
    delete("/deposits/:id", Deposits.Controller, :delete)

    # Credit Memos
    get("/credit_memos", CreditMemos.Controller, :index)
    post("/credit_memos", CreditMemos.Controller, :create)
    get("/credit_memos/:id", CreditMemos.Controller, :show)
    put("/credit_memos/:id", CreditMemos.Controller, :update)
    delete("/credit_memos/:id", CreditMemos.Controller, :delete)
    post("/credit_memos/:id/submit", CreditMemos.Controller, :submit)
    post("/credit_memos/:id/approve", CreditMemos.Controller, :approve)
    post("/credit_memos/:id/reject", CreditMemos.Controller, :reject)
    post("/credit_memos/:id/void", CreditMemos.Controller, :void)

    # Dataset API endpoints (saved views as consumable datasets)
    get("/datasets", DatasetController, :index)
    get("/datasets/:id", DatasetController, :show)
    get("/datasets/:id/data", DatasetController, :data)
    post("/datasets/:id/export", DatasetController, :export)
  end

  scope "/v1", BackfillWeb.Api, as: :api do
    pipe_through([:api, :api_auth, :api_report_rate_limit])

    get("/summary/reports/income_statement", SummaryController, :income_statement,
      private: %{api_surface: :summary},
      log: false
    )

    get("/summary/reports/trial_balance", SummaryController, :trial_balance,
      private: %{api_surface: :summary},
      log: false
    )

    get("/summary/reports/balance_sheet", SummaryController, :balance_sheet,
      private: %{api_surface: :summary},
      log: false
    )

    get("/summary/reports/cash_flow", SummaryController, :cash_flow,
      private: %{api_surface: :summary},
      log: false
    )

    get("/summary/activity/invoices", SummaryController, :invoices,
      private: %{api_surface: :summary},
      log: false
    )

    get("/summary/activity/payments", SummaryController, :payments,
      private: %{api_surface: :summary},
      log: false
    )

    get("/summary/activity/journals", SummaryController, :journals,
      private: %{api_surface: :summary},
      log: false
    )

    get("/summary/activity/bank", SummaryController, :bank,
      private: %{api_surface: :summary},
      log: false
    )

    # Report API endpoints
    get("/reports/trial_balance", ReportsController, :trial_balance)
    get("/reports/income_statement", ReportsController, :income_statement)
    get("/reports/balance_sheet", ReportsController, :balance_sheet)
    get("/reports/cash_flow", ReportsController, :cash_flow)

    # Report export endpoints (CSV)
    post("/reports/trial_balance/export", ReportsController, :export_trial_balance)
    post("/reports/income_statement/export", ReportsController, :export_income_statement)
    post("/reports/balance_sheet/export", ReportsController, :export_balance_sheet)
    post("/reports/cash_flow/export", ReportsController, :export_cash_flow)

    # Report export endpoints (PDF)
    post(
      "/reports/income_statement/export_pdf",
      ReportsController,
      :export_income_statement_pdf
    )

    post("/reports/balance_sheet/export_pdf", ReportsController, :export_balance_sheet_pdf)

    post("/reports/cash_flow/export_pdf", ReportsController, :export_cash_flow_pdf)
  end

  # Platform webhooks (separate from per-tenant connector webhooks)
  scope "/webhooks/stripe", BackfillWeb.Api, as: :platform_stripe_webhook do
    pipe_through([:api])

    post("/financial_connections", PlatformFcWebhookController, :handle)
  end

  scope "/webhooks", BackfillWeb do
    pipe_through([:api])

    post("/billing", BillingWebhookController, :handle)
  end

  defp put_script_nonce(conn, _opts) do
    nonce = Base.encode64(:crypto.strong_rand_bytes(18))

    policy =
      String.replace(
        @browser_headers["content-security-policy"],
        "script-src 'self'",
        "script-src 'self' 'nonce-#{nonce}'"
      )

    conn
    |> assign(:csp_nonce, nonce)
    |> put_resp_header("content-security-policy", policy)
  end
end
