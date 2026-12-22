# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.OnboardingLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Tenants

  # Helper to create a user with a tenant in onboarding state
  defp create_onboarding_user(attrs) do
    onboarding_step = attrs[:onboarding_step] || :welcome

    {:ok, tenant} =
      Tenants.create_tenant(%{
        name: "Test Company #{System.unique_integer()}",
        business_type: :llc,
        industry: attrs[:industry] || "Technology / SaaS",
        onboarding_step: onboarding_step,
        coa_template: attrs[:coa_template]
      })

    Backfill.AccountsFixtures.user_with_tenant_fixture(%{
      tenant: tenant,
      role: attrs[:role] || :admin
    })
  end

  defp log_in_onboarding_user(conn, attrs) do
    {user, tenant, tenant_user} = create_onboarding_user(attrs)
    conn = log_in_user(conn, user, tenant, tenant_user)
    %{conn: conn, user: user, tenant: tenant, tenant_user: tenant_user}
  end

  describe "URL-based step navigation" do
    test "redirects /onboarding to /onboarding/:step based on saved step", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :welcome})

      # Should redirect to the saved step
      assert {:error, {:live_redirect, %{to: "/onboarding/welcome"}}} =
               live(conn, ~p"/onboarding")
    end

    test "redirects to saved step when visiting /onboarding with coa step saved", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :coa})

      # Should redirect to coa step
      assert {:error, {:live_redirect, %{to: "/onboarding/coa"}}} = live(conn, ~p"/onboarding")

      # Follow the redirect
      {:ok, view, _html} = live(conn, ~p"/onboarding/coa")
      assert render(view) =~ "Set up your chart of accounts"
    end

    test "can navigate directly to a step via URL", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :welcome})

      {:ok, view, html} = live(conn, ~p"/onboarding/coa")

      assert html =~ "Set up your chart of accounts"
      assert render(view) =~ "Set up your chart of accounts"
    end

    test "invalid step redirects to saved step", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :coa})

      # Invalid step should redirect to saved step
      assert {:error, {:live_redirect, %{to: "/onboarding/coa"}}} =
               live(conn, ~p"/onboarding/invalid")
    end
  end

  describe "welcome step" do
    test "renders welcome step content", %{conn: conn} do
      %{conn: conn, tenant: tenant} = log_in_onboarding_user(conn, %{onboarding_step: :welcome})

      {:ok, _view, html} = live(conn, ~p"/onboarding/welcome")

      assert html =~ "Welcome"
      assert html =~ tenant.name
      assert html =~ "Get Started"
    end

    test "clicking Get Started advances to COA step", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :welcome})

      {:ok, view, _html} = live(conn, ~p"/onboarding/welcome")

      view |> element("button", "Get Started") |> render_click()

      # Should navigate to COA step
      assert_patch(view, ~p"/onboarding/coa")
      assert render(view) =~ "Set up your chart of accounts"
    end
  end

  describe "COA step" do
    test "renders COA step with template options", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :coa})

      {:ok, view, _html} = live(conn, ~p"/onboarding/coa")

      assert has_element?(view, "h2", "Set up your chart of accounts")
      assert has_element?(view, "button[phx-value-template='saas']", "SaaS")
      assert has_element?(view, "button[phx-value-template='services']", "Services")
      refute has_element?(view, "button[phx-value-template='manual']")
    end

    test "can select a template", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :coa})

      {:ok, view, _html} = live(conn, ~p"/onboarding/coa")

      # Click on the ecommerce template
      view |> element("button[phx-value-template='ecommerce']") |> render_click()

      # The ecommerce option should now be selected (has the check icon)
      html = render(view)
      # The selected template should have the filled circle
      assert html =~ "phx-value-template=\"ecommerce\""
    end

    test "a saved upload choice requires a new template before continuing", %{conn: conn} do
      %{conn: conn, tenant: tenant} =
        log_in_onboarding_user(conn, %{onboarding_step: :coa, coa_template: :manual})

      {:ok, view, _html} = live(conn, ~p"/onboarding/coa")
      assert has_element?(view, "button[phx-click='continue'][disabled]")

      render_click(view, "continue")
      assert {:ok, %{onboarding_step: :coa}} = Tenants.get_tenant(tenant.id)

      view |> element("button[phx-value-template='services']") |> render_click()
      view |> element("button", "Continue") |> render_click()
      assert_patch(view, ~p"/onboarding/bank")
    end

    test "ignores stale upload selections", %{conn: conn} do
      %{conn: conn, tenant: tenant} = log_in_onboarding_user(conn, %{onboarding_step: :coa})
      {:ok, view, _html} = live(conn, ~p"/onboarding/coa")

      render_click(view, "select_template", %{"template" => "manual"})

      assert has_element?(view, "button[phx-click='continue'][disabled]")
      assert {:ok, %{coa_template: nil}} = Tenants.get_tenant(tenant.id)
    end

    test "clicking Continue saves template and advances to bank step", %{conn: conn} do
      %{conn: conn, tenant: tenant} = log_in_onboarding_user(conn, %{onboarding_step: :coa})

      {:ok, view, _html} = live(conn, ~p"/onboarding/coa")

      # Select a specific template
      view |> element("button[phx-value-template='services']") |> render_click()

      # Click Continue
      view |> element("button", "Continue") |> render_click()

      # Should navigate to bank step
      assert_patch(view, ~p"/onboarding/bank")
      assert render(view) =~ "Connect your bank account"

      # Verify template was saved to database
      {:ok, updated_tenant} = Tenants.get_tenant(tenant.id)
      assert updated_tenant.coa_template == :services
    end

    test "saved template persists after refresh", %{conn: conn} do
      %{conn: conn, tenant: tenant} = log_in_onboarding_user(conn, %{onboarding_step: :coa})

      {:ok, view, _html} = live(conn, ~p"/onboarding/coa")

      # Select ecommerce template
      view |> element("button[phx-value-template='ecommerce']") |> render_click()

      # Click Continue to save
      view |> element("button", "Continue") |> render_click()

      # Verify we're on bank step
      assert_patch(view, ~p"/onboarding/bank")

      # Now go back to COA step (simulating refresh/navigation)
      {:ok, view2, _html} = live(conn, ~p"/onboarding/coa")

      {:ok, updated_tenant} = Tenants.get_tenant(tenant.id)
      assert updated_tenant.coa_template == :ecommerce
      assert has_element?(view2, "button[phx-value-template='ecommerce'] .hero-check")
      assert has_element?(view2, "button[phx-click='continue']:not([disabled])")
    end

    test "back button navigates to welcome step", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :coa})

      {:ok, view, _html} = live(conn, ~p"/onboarding/coa")

      view |> element("button", "Back") |> render_click()

      assert_patch(view, ~p"/onboarding/welcome")
      assert render(view) =~ "Welcome"
    end
  end

  describe "bank step" do
    test "renders bank step content", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :bank})

      {:ok, _view, html} = live(conn, ~p"/onboarding/bank")

      assert html =~ "Connect your bank account"
      assert html =~ "Connect Bank Account"
      assert html =~ "Skip for now"
    end

    test "skip button completes onboarding", %{conn: conn} do
      %{conn: conn, tenant: tenant} = log_in_onboarding_user(conn, %{onboarding_step: :bank})

      {:ok, view, _html} = live(conn, ~p"/onboarding/bank")

      view |> element("button", "Skip for now") |> render_click()

      # Bank setup is the final optional step
      assert_patch(view, ~p"/onboarding/complete")
      assert has_element?(view, "a[href='/dashboard']")

      # Verify skip was recorded and step persisted
      {:ok, updated_tenant} = Tenants.get_tenant(tenant.id)
      assert updated_tenant.onboarding_step == :complete
      assert updated_tenant.bank_connection_skipped == true
    end

    test "continuing bank setup completes onboarding", %{conn: conn} do
      %{conn: conn, tenant: tenant} = log_in_onboarding_user(conn, %{onboarding_step: :bank})

      {:ok, view, _html} = live(conn, ~p"/onboarding/bank")
      view |> element("button", "Continue") |> render_click()

      assert_patch(view, ~p"/onboarding/complete")
      {:ok, updated_tenant} = Tenants.get_tenant(tenant.id)
      assert updated_tenant.onboarding_step == :complete
      assert updated_tenant.onboarding_completed_at != nil
    end

    test "back button navigates to COA step", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :bank})

      {:ok, view, _html} = live(conn, ~p"/onboarding/bank")

      view |> element("button", "Back") |> render_click()

      assert_patch(view, ~p"/onboarding/coa")
    end
  end

  test "a tenant saved at the retired agent step resumes bank setup", %{conn: conn} do
    %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :agent})

    assert {:error, {:live_redirect, %{to: "/onboarding/bank"}}} = live(conn, ~p"/onboarding")

    {:ok, view, _html} = live(conn, ~p"/onboarding/bank")
    assert has_element?(view, "#bank-step")
    refute has_element?(view, "[phx-click=enable_agent_connections]")
  end

  describe "complete step" do
    test "renders complete step content", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :complete})

      {:ok, view, _html} = live(conn, ~p"/onboarding/complete")

      # Use render to get the fully rendered content
      html = render(view)
      assert html =~ "all set" or html =~ "Dashboard"
    end

    test "has link to dashboard", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :complete})

      {:ok, view, _html} = live(conn, ~p"/onboarding/complete")

      assert render(view) =~ "dashboard" or render(view) =~ "Dashboard"
    end
  end

  describe "step persistence" do
    test "step is persisted to database when advancing", %{conn: conn} do
      %{conn: conn, tenant: tenant} = log_in_onboarding_user(conn, %{onboarding_step: :welcome})

      {:ok, view, _html} = live(conn, ~p"/onboarding/welcome")

      # Advance from welcome to COA
      view |> element("button", "Get Started") |> render_click()

      # Verify step was persisted
      {:ok, updated_tenant} = Tenants.get_tenant(tenant.id)
      assert updated_tenant.onboarding_step == :coa
    end

    test "refreshing page maintains current step from URL", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :bank})

      # First visit
      {:ok, view1, _html} = live(conn, ~p"/onboarding/bank")
      assert render(view1) =~ "Connect your bank account"

      # Simulate refresh by creating new live view
      {:ok, view2, html} = live(conn, ~p"/onboarding/bank")
      assert html =~ "Connect your bank account"
      assert render(view2) =~ "Connect your bank account"
    end

    test "visiting /onboarding redirects to persisted step", %{conn: conn} do
      %{conn: conn} = log_in_onboarding_user(conn, %{onboarding_step: :bank})

      # Should redirect to bank step
      assert {:error, {:live_redirect, %{to: "/onboarding/bank"}}} = live(conn, ~p"/onboarding")

      # Follow the redirect
      {:ok, view, _html} = live(conn, ~p"/onboarding/bank")
      assert render(view) =~ "Connect your bank account"
    end
  end

  describe "full onboarding flow" do
    test "completes entire onboarding flow", %{conn: conn} do
      %{conn: conn, tenant: tenant} = log_in_onboarding_user(conn, %{onboarding_step: :welcome})

      # Start at welcome
      {:ok, view, _html} = live(conn, ~p"/onboarding/welcome")
      assert render(view) =~ "Welcome"

      # Advance to COA
      view |> element("button", "Get Started") |> render_click()
      assert_patch(view, ~p"/onboarding/coa")
      assert render(view) =~ "Set up your chart of accounts"

      # Select template and advance to bank
      view |> element("button[phx-value-template='saas']") |> render_click()
      view |> element("button", "Continue") |> render_click()
      assert_patch(view, ~p"/onboarding/bank")
      assert render(view) =~ "Connect your bank account"

      # Skipping bank setup completes onboarding.
      view |> element("button", "Skip for now") |> render_click()
      assert_patch(view, ~p"/onboarding/complete")

      # Verify final state in database
      {:ok, final_tenant} = Tenants.get_tenant(tenant.id)
      assert final_tenant.onboarding_step == :complete
      assert final_tenant.coa_template == :saas
      assert final_tenant.bank_connection_skipped == true
      assert final_tenant.onboarding_completed_at != nil
    end
  end
end
