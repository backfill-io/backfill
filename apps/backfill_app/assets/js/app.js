// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import DetailPane from "./hooks/detail_pane"
import ClickAwayClose from "./hooks/click_away_close"
import {AssistantPanel, AssistantContext} from "./hooks/assistant_panel"
// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import topbar from "../vendor/topbar"
import Alpine from "@alpinejs/csp"

// Register Alpine.js data components (CSP build requires pre-registered components)
Alpine.data("navCollapse", () => ({
  open: false,
  init() {
    this.open = this.$el.dataset.defaultOpen === "true"
  },
  toggle() { this.open = !this.open },
  chevronClass() { return this.open ? "rotate-180" : "" }
}))

window.Alpine = Alpine
Alpine.start()
import StableScroll from "./hooks/stable_scroll"
import NavScroll from "./hooks/nav_scroll"
import StripeFcLink from "./hooks/stripe_fc_link"
import Sortable from "./hooks/sortable"
import RechartsChart from "./hooks/recharts"
import LineItemsGridScroll from "./hooks/line_items_grid_scroll"
import FloatingDropdown from "./hooks/floating_dropdown"
import ItemCombobox from "./hooks/item_combobox"
import AccountCombobox from "./hooks/account_combobox"
import ResizablePanes from "./hooks/resizable_panes"

function initializeTheme() {
  const getSystemTheme = () =>
    window.matchMedia("(prefers-color-scheme: light)").matches ? "light" : "dark"

  const applyTheme = (resolved) =>
    document.documentElement.setAttribute("data-theme", resolved)

  const getStoredTheme = () => {
    try {
      return localStorage.getItem("phx:theme")
    } catch (_error) {
      return null
    }
  }

  const setStoredTheme = (theme) => {
    try {
      localStorage.setItem("phx:theme", theme)
    } catch (_error) {
      // Keep the page themed even when storage is unavailable.
    }
  }

  const setTheme = (theme) => {
    setStoredTheme(theme)
    document.documentElement.setAttribute("data-theme-choice", theme)
    applyTheme(theme === "system" ? getSystemTheme() : theme)
  }

  setTheme(
    getStoredTheme() ||
      document.documentElement.getAttribute("data-theme-choice") ||
      "system"
  )

  window.matchMedia("(prefers-color-scheme: light)").addEventListener("change", () => {
    if (document.documentElement.getAttribute("data-theme-choice") === "system") {
      applyTheme(getSystemTheme())
    }
  })
  window.addEventListener("storage", (e) => e.key === "phx:theme" && setTheme(e.newValue || "system"))
  window.addEventListener("phx:set-theme", (e) => setTheme(e.target.dataset.phxTheme))
}

initializeTheme()

// Hooks
const Hooks = {}
Hooks.AssistantPanel = AssistantPanel
Hooks.AssistantContext = AssistantContext

Hooks.StableScroll = StableScroll
Hooks.StripeFcLink = StripeFcLink
Hooks.Sortable = Sortable
Hooks.RechartsChart = RechartsChart
Hooks.LineItemsGridScroll = LineItemsGridScroll
Hooks.FloatingDropdown = FloatingDropdown
Hooks.ItemCombobox = ItemCombobox
Hooks.AccountCombobox = AccountCombobox
Hooks.ResizablePanes = ResizablePanes

// Send search edits directly to the picker, including in standalone filters.
Hooks.SearchableSelect = {
  mounted() {
    this.onInput = event => {
      event.stopPropagation()
      this.pushEventTo(this.el, "search", {value: this.el.value})
    }
    // Keep the search input's change event on blur out of parent form validation.
    this.onChange = event => event.stopPropagation()
    this.el.addEventListener("input", this.onInput)
    this.el.addEventListener("change", this.onChange)

    this.onKeyDown = event => {
      const key = event.key
      if (!["Enter", "ArrowDown", "ArrowUp", "Escape"].includes(key)) return
      if (event.isComposing || event.keyCode === 229) {
        event.stopPropagation()
        return
      }
      if (key === "Escape" && this.el.getAttribute("aria-expanded") !== "true") return

      event.preventDefault()
      event.stopPropagation()
      this.pushEventTo(this.el, "keydown", {key})
    }
    this.el.addEventListener("keydown", this.onKeyDown)
  },

  updated() {
    const label = this.el.dataset.selectedLabel
    if (this.el.getAttribute("aria-expanded") === "false" && this.el.value !== label) {
      // LiveView preserves the value of a focused input, even when the
      // component closes and switches from the query to the selected label.
      this.el.value = label
      if (this.el === document.activeElement) this.el.select()
    }

    cancelAnimationFrame(this.scrollFrame)
    const activeId = this.el.getAttribute("aria-activedescendant")
    if (activeId) {
      this.scrollFrame = requestAnimationFrame(() => {
        document.getElementById(activeId)?.scrollIntoView({block: "nearest", inline: "nearest"})
      })
    }
  },

  destroyed() {
    this.el.removeEventListener("input", this.onInput)
    this.el.removeEventListener("change", this.onChange)
    this.el.removeEventListener("keydown", this.onKeyDown)
    cancelAnimationFrame(this.scrollFrame)
  }
}

// ScrollToSelected Hook - scrolls dropdown to show selected option when opened
Hooks.ScrollToSelected = {
  mounted() {
    this.scrollToSelected()
  },
  scrollToSelected() {
    requestAnimationFrame(() => {
      const selected = this.el.querySelector('[data-selected="true"]')
      if (selected) {
        selected.scrollIntoView({ block: 'nearest' })
      }
    })
  }
}

// Command Palette Hook - handles keyboard shortcuts
Hooks.CommandPalette = {
  mounted() {
    this.isInlineMode = false

    this.handleKeyDown = (e) => {
      // Open on Cmd+K (Mac) or Ctrl+K (Windows/Linux)
      if ((e.metaKey || e.ctrlKey) && e.key === 'k') {
        e.preventDefault()
        // Focus the toolbar input if it exists, otherwise open standalone
        const toolbarInput = document.getElementById('toolbar-search-input')
        if (toolbarInput) {
          toolbarInput.focus()
        } else {
          this.pushEvent("open", {})
        }
      }
    }

    this.handlePaletteKeyDown = (e) => {
      switch (e.key) {
        case 'Escape':
          e.preventDefault()
          this.closePalette()
          break
        case 'ArrowUp':
          e.preventDefault()
          this.pushEvent("move_up", {})
          break
        case 'ArrowDown':
          e.preventDefault()
          this.pushEvent("move_down", {})
          break
        case 'Enter':
          e.preventDefault()
          this.pushEvent("confirm", {})
          break
      }
    }

    this.closePalette = () => {
      this.pushEvent("close", {})
      // Clear and blur toolbar input when closing
      const toolbarInput = document.getElementById('toolbar-search-input')
      if (toolbarInput) {
        toolbarInput.value = ''
        toolbarInput.blur()
      }
      this.isInlineMode = false
    }

    // Handle navigation events from server - use Phoenix live navigation
    this.handleEvent("navigate", ({path}) => {
      if (path) {
        // Clear toolbar input on navigation
        const toolbarInput = document.getElementById('toolbar-search-input')
        if (toolbarInput) toolbarInput.value = ''

        // Create a temporary link and click it to trigger Phoenix live navigation
        const link = document.createElement('a')
        link.href = path
        link.setAttribute('data-phx-link', 'redirect')
        link.setAttribute('data-phx-link-state', 'push')
        link.style.display = 'none'
        document.body.appendChild(link)
        link.click()
        document.body.removeChild(link)
      }
    })

    // Listen for toolbar input focus (inline mode)
    this.handleOpenInline = () => {
      this.isInlineMode = true
      this.pushEvent("open_inline", {})
    }
    window.addEventListener('phx:open-command-palette-inline', this.handleOpenInline)

    // Listen for toolbar search input changes
    this.handleToolbarSearch = (e) => {
      if (this.isInlineMode) {
        this.pushEvent("search", { query: e.detail.query })
      }
    }
    window.addEventListener('phx:toolbar-search', this.handleToolbarSearch)

    // Listen for nav button clicks (window event from other LiveViews) - standalone mode
    this.handleOpenEvent = () => {
      this.isInlineMode = false
      this.pushEvent("open", {})
    }
    window.addEventListener('phx:open-command-palette', this.handleOpenEvent)

    // Global listener for keyboard shortcut
    document.addEventListener('keydown', this.handleKeyDown)

    // Handle keyboard navigation when palette is open.
    // Uses capture phase + stopImmediatePropagation so arrow/enter/escape
    // keys don't also trigger phx-window-keydown on the list page behind.
    this.handleGlobalKeyDown = (e) => {
      const dialog = this.el.querySelector('[role="dialog"]')
      if (!dialog) return

      // Only handle if focus is in toolbar input or palette
      const toolbarInput = document.getElementById('toolbar-search-input')
      const activeEl = document.activeElement
      if (activeEl !== toolbarInput && !dialog.contains(activeEl)) return

      if (['ArrowUp', 'ArrowDown', 'Enter', 'Escape'].includes(e.key)) {
        e.stopImmediatePropagation()
      }
      this.handlePaletteKeyDown(e)
    }
    document.addEventListener('keydown', this.handleGlobalKeyDown, true)

    // Observer to handle palette open/close
    this.observer = new MutationObserver(() => {
      const dialog = this.el.querySelector('[role="dialog"]')
      if (dialog && !this.isInlineMode) {
        // Standalone mode - focus the palette input
        const input = document.getElementById('command-palette-input')
        if (input) input.focus()
      }
    })
    this.observer.observe(this.el, { childList: true, subtree: true })
  },

  destroyed() {
    document.removeEventListener('keydown', this.handleKeyDown)
    document.removeEventListener('keydown', this.handleGlobalKeyDown, true)
    window.removeEventListener('phx:open-command-palette', this.handleOpenEvent)
    window.removeEventListener('phx:open-command-palette-inline', this.handleOpenInline)
    window.removeEventListener('phx:toolbar-search', this.handleToolbarSearch)
    if (this.observer) this.observer.disconnect()
  }
}

// Command Palette Position Hook - positions dropdown under toolbar search
Hooks.CommandPalettePosition = {
  mounted() {
    this.position()
    window.addEventListener('resize', () => this.position())
  },
  updated() {
    this.position()
  },
  position() {
    const searchInput = document.getElementById('toolbar-search-container')
    if (searchInput) {
      const rect = searchInput.getBoundingClientRect()
      if (window.innerWidth < 640) {
        this.el.style.left = '0px'
        this.el.style.width = '100vw'
      } else {
        this.el.style.left = rect.left + 'px'
        this.el.style.width = rect.width + 'px'
      }
      this.el.style.top = (rect.bottom + 4) + 'px'
    }
  },
  destroyed() {
    window.removeEventListener('resize', () => this.position())
  }
}

// ToolbarSearch Hook - dispatches command-palette events from the global search
// input. Replaces inline onfocus/oninput handlers so the strict CSP (no
// 'unsafe-inline' in script-src) does not block them.
Hooks.ToolbarSearch = {
  mounted() {
    this.handleFocus = () => {
      window.dispatchEvent(new CustomEvent('phx:open-command-palette-inline'))
    }
    this.handleInput = () => {
      window.dispatchEvent(
        new CustomEvent('phx:toolbar-search', { detail: { query: this.el.value } })
      )
    }
    this.el.addEventListener('focus', this.handleFocus)
    this.el.addEventListener('input', this.handleInput)
  },
  destroyed() {
    this.el.removeEventListener('focus', this.handleFocus)
    this.el.removeEventListener('input', this.handleInput)
  }
}

// ScrollToBottom Hook - auto-scrolls to bottom on mount and updates
Hooks.ScrollToBottom = {
  mounted() {
    this.scrollToBottom()
  },
  updated() {
    this.scrollToBottom()
  },
  scrollToBottom() {
    requestAnimationFrame(() => {
      this.el.scrollTop = this.el.scrollHeight
    })
  }
}

// DownloadUrl Hook - triggers browser download from a URL via hidden iframe
Hooks.DownloadUrl = {
  mounted() {
    this.handleEvent("download_url", ({url}) => {
      const iframe = document.createElement('iframe')
      iframe.style.display = 'none'
      iframe.src = url
      document.body.appendChild(iframe)
      // Clean up after download starts
      setTimeout(() => document.body.removeChild(iframe), 10000)
    })
  }
}

// ListPageHotkeys Hook - detail-pane navigation for shared list pages
Hooks.ListPageHotkeys = {
  mounted() {
    this.onKeyDown = (e) => {
      if (!["Escape", "ArrowDown", "ArrowUp", "ArrowLeft", "ArrowRight"].includes(e.key)) return
      if (["Escape", "ArrowDown", "ArrowUp"].includes(e.key) && this.el.dataset.detailOpen !== "true") return
      if (this.isInteractiveTarget(e.target)) return

      e.preventDefault()
      this.pushEvent("list_keydown", {key: e.key}, () => this.scheduleScrollSelectedRow())
    }

    window.addEventListener("keydown", this.onKeyDown)
    this.observeLayout()
    this.scheduleScrollSelectedRow()
  },
  updated() {
    this.observeLayout()
    this.scheduleScrollSelectedRow()
  },
  destroyed() {
    window.removeEventListener("keydown", this.onKeyDown)
    this.observer?.disconnect()
  },
  isInteractiveTarget(target) {
    if (!(target instanceof Element)) return false

    return Boolean(
      target.closest(
        'input, textarea, select, button, a[href], [contenteditable="true"], [role="button"], [role="menu"], [role="menuitem"], [role="textbox"], [data-list-hotkeys-ignore]'
      )
    )
  },
  observeLayout() {
    const layout = this.el.closest("#list-page-layout")
    if (!layout || layout === this.observedLayout) return

    this.observer?.disconnect()
    this.observedLayout = layout
    this.observer = new MutationObserver(() => this.scheduleScrollSelectedRow())
    this.observer.observe(layout, {
      subtree: true,
      childList: true,
      attributes: true,
      attributeFilter: ["data-list-row-selected"]
    })
  },
  scheduleScrollSelectedRow() {
    if (this.el.dataset.detailOpen !== "true") return
    if (this.scrollScheduled) return

    this.scrollScheduled = true
    requestAnimationFrame(() => {
      this.scrollScheduled = false
      this.scrollSelectedRow()
      setTimeout(() => this.scrollSelectedRow(), 80)
      setTimeout(() => this.scrollSelectedRow(), 180)
    })
  },
  scrollSelectedRow() {
    if (this.el.dataset.detailOpen !== "true") return

    requestAnimationFrame(() => {
      const layout = this.el.closest("#list-page-layout")
      const selectedRow = layout?.querySelector('[data-list-row-selected="true"]')
      selectedRow?.scrollIntoView({block: "center", inline: "nearest", behavior: "smooth"})
    })
  }
}

// Download Hook for CSV exports
Hooks.DownloadHook = {
  mounted() {
    this.handleEvent("download", ({filename, content, content_type}) => {
      const blob = new Blob([content], {type: content_type})
      const url = URL.createObjectURL(blob)
      const a = document.createElement('a')
      a.href = url
      a.download = filename
      document.body.appendChild(a)
      a.click()
      document.body.removeChild(a)
      URL.revokeObjectURL(url)
    })
  }
}

// Download Hook for binary files (PDF, etc.) - handles base64 encoded data
// Also handles clipboard copy events
Hooks.BinaryDownload = {
  mounted() {
    this.handleEvent("download_file", ({data, filename, content_type}) => {
      // Decode base64 to binary
      const binaryString = atob(data)
      const bytes = new Uint8Array(binaryString.length)
      for (let i = 0; i < binaryString.length; i++) {
        bytes[i] = binaryString.charCodeAt(i)
      }
      const blob = new Blob([bytes], {type: content_type})
      const url = URL.createObjectURL(blob)
      const a = document.createElement('a')
      a.href = url
      a.download = filename
      document.body.appendChild(a)
      a.click()
      document.body.removeChild(a)
      URL.revokeObjectURL(url)
    })

    // Handle clipboard copy events
    this.handleEvent("copy_to_clipboard", ({text}) => {
      this.copyToClipboard(text)
    })
  },

  async copyToClipboard(text) {
    try {
      await navigator.clipboard.writeText(text)
    } catch (err) {
      // Fallback for older browsers or non-HTTPS contexts
      const textArea = document.createElement('textarea')
      textArea.value = text
      textArea.style.position = 'fixed'
      textArea.style.left = '-999999px'
      textArea.style.top = '-999999px'
      document.body.appendChild(textArea)
      textArea.focus()
      textArea.select()
      try {
        document.execCommand('copy')
      } catch (e) {
        // Silent fail
      }
      document.body.removeChild(textArea)
    }
  }
}

// Clipboard Hook - copies text to clipboard
// Handles server-pushed "copy_to_clipboard" events AND direct clicks
Hooks.Clipboard = {
  mounted() {
    // Handle server-pushed events (for cases where server needs to look up data)
    this.handleEvent("copy_to_clipboard", ({text}) => {
      this.copyToClipboard(text)
    })

    // Handle direct clicks on elements with data-copy attribute
    // This preserves user gesture context for clipboard API
    this.el.addEventListener("click", (e) => {
      const copyBtn = e.target.closest("[data-copy]")
      if (copyBtn) {
        this.copyToClipboard(copyBtn.dataset.copy)
      }
    })
  },

  async copyToClipboard(text) {
    try {
      await navigator.clipboard.writeText(text)
    } catch (err) {
      // Fallback for older browsers or non-HTTPS contexts
      const textArea = document.createElement('textarea')
      textArea.value = text
      textArea.style.position = 'fixed'
      textArea.style.left = '-999999px'
      textArea.style.top = '-999999px'
      document.body.appendChild(textArea)
      textArea.focus()
      textArea.select()
      try {
        document.execCommand('copy')
      } catch (e) {
        // Silent fail
      }
      document.body.removeChild(textArea)
    }
  }
}

// TogglePassword Hook - show/hide password field
Hooks.TogglePassword = {
  mounted() {
    const btn = this.el.querySelector("[data-toggle-password]")
    const input = this.el.querySelector("input")
    const showIcon = this.el.querySelector(".toggle-show")
    const hideIcon = this.el.querySelector(".toggle-hide")

    if (btn && input) {
      btn.addEventListener("click", () => {
        const isPassword = input.type === "password"
        input.type = isPassword ? "text" : "password"
        showIcon.classList.toggle("hidden", isPassword)
        hideIcon.classList.toggle("hidden", !isPassword)
      })
    }
  }
}

// UnsavedChanges Hook - warns before navigating away from dirty forms
Hooks.UnsavedChanges = {
  mounted() {
    this.dirty = false
    this.handleEvent("set_dirty", ({dirty}) => {
      this.dirty = dirty
    })
    this.handleEvent("confirm_leave", () => {
      if (confirm("You have unsaved changes. Are you sure you want to leave?")) {
        this.pushEvent("force_close", {})
      }
    })
    this.beforeUnload = (e) => {
      if (this.dirty) {
        e.preventDefault()
        e.returnValue = ""
      }
    }
    window.addEventListener("beforeunload", this.beforeUnload)
  },
  destroyed() {
    window.removeEventListener("beforeunload", this.beforeUnload)
  }
}

// MobileNav Hook - closes mobile nav on Escape key
Hooks.MobileNav = {
  mounted() {
    this._onKeydown = (e) => {
      if (e.key === "Escape") {
        const nav = document.getElementById("main-nav")
        const backdrop = document.getElementById("nav-backdrop")
        if (nav && !nav.classList.contains("-translate-x-full")) {
          nav.classList.add("-translate-x-full")
          backdrop?.classList.add("hidden")
        }
      }
    }
    document.addEventListener("keydown", this._onKeydown)
  },
  destroyed() {
    document.removeEventListener("keydown", this._onKeydown)
  }
}

Hooks.NavScroll = NavScroll

Hooks.ClickAwayClose = ClickAwayClose
Hooks.DetailPane = DetailPane

// Upload Panel Hook - listens for toolbar trigger and opens file picker
Hooks.ChecklistDismiss = {
  mounted() {
    const tenantId = this.el.dataset.tenantId
    if (tenantId && localStorage.getItem(`checklist_dismissed_${tenantId}`)) {
      this.pushEvent("dismiss_checklist", {})
    } else {
      this.el.classList.remove("hidden")
    }
    this.el.addEventListener("click", (e) => {
      if (e.target.closest("[phx-click='dismiss_checklist']") && tenantId) {
        localStorage.setItem(`checklist_dismissed_${tenantId}`, "1")
      }
    })
  }
}

Hooks.UploadPanel = {
  mounted() {
    this.handleTriggerUpload = (e) => {
      const hint = e.detail && e.detail.document_type_hint
      this.pushEvent("request_scan", { document_type_hint: hint || null })
    }
    this.handleChooseScanFiles = () => {
      const fileInput = this.el.querySelector('input[type="file"]')
      if (fileInput) fileInput.click()
    }
    window.addEventListener('phx:trigger-upload', this.handleTriggerUpload)
    this.el.addEventListener('phx:choose-scan-files', this.handleChooseScanFiles)
  },
  destroyed() {
    window.removeEventListener('phx:trigger-upload', this.handleTriggerUpload)
    this.el.removeEventListener('phx:choose-scan-files', this.handleChooseScanFiles)
  }
}

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 10000,
  params: {_csrf_token: csrfToken},
  hooks: Hooks
})

// Handle unrecoverable channel errors (e.g., "unmatched topic" after server restart)
// These occur when the server-side LiveView process dies but the client still holds
// references to stale topics. The only recovery is a full page reload.
let reloadScheduled = false
const MAX_RELOAD_ATTEMPTS = 3
const RELOAD_WINDOW_MS = 30000 // Reset counter after 30s of stability

function scheduleReloadOnStaleSession() {
  if (reloadScheduled) return

  // Track reload attempts to prevent infinite loops during extended outages
  const now = Date.now()
  const stored = sessionStorage.getItem("lv_reload_state")
  let state = stored ? JSON.parse(stored) : { count: 0, firstAttempt: now }

  // Reset counter if enough time has passed (session became stable)
  if (now - state.firstAttempt > RELOAD_WINDOW_MS) {
    state = { count: 0, firstAttempt: now }
  }

  state.count++
  sessionStorage.setItem("lv_reload_state", JSON.stringify(state))

  if (state.count > MAX_RELOAD_ATTEMPTS) {
    console.error("LiveView session expired. Auto-reload disabled after multiple attempts. Please refresh manually.")
    return
  }

  reloadScheduled = true
  console.warn(`LiveView session expired, reloading page (attempt ${state.count}/${MAX_RELOAD_ATTEMPTS})...`)
  setTimeout(() => window.location.reload(), 1000)
}

// Catch synchronous errors
window.addEventListener("error", (event) => {
  const message = event.message || event.error?.message || ""
  if (message.includes("unmatched topic")) {
    scheduleReloadOnStaleSession()
  }
})

// Catch async/promise rejection errors
window.addEventListener("unhandledrejection", (event) => {
  const reason = event.reason?.message || String(event.reason || "")
  if (reason.includes("unmatched topic")) {
    event.preventDefault()
    scheduleReloadOnStaleSession()
  }
})

// Show progress bar on live navigation and form submits
const configureTopbar = () => {
  const primaryColor = getComputedStyle(document.documentElement).getPropertyValue("--color-primary").trim()
  topbar.config({barColors: {0: primaryColor || "oklch(62% 0.20 275)"}, shadowColor: "rgba(0, 0, 0, .3)"})
}
configureTopbar()
window.addEventListener("phx:page-loading-start", _info => {
  configureTopbar()
  topbar.show(300)
})
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// connect if there are any LiveViews on the page
liveSocket.connect()

// Global clipboard handler for elements with data-copy attribute
// This preserves user gesture context for clipboard API permissions
document.addEventListener("click", async (e) => {
  const copyBtn = e.target.closest("[data-copy]")
  if (copyBtn) {
    e.preventDefault()
    const text = copyBtn.dataset.copy

    try {
      await navigator.clipboard.writeText(text)
    } catch (err) {
      // Fallback for older browsers or non-HTTPS contexts
      const textArea = document.createElement('textarea')
      textArea.value = text
      textArea.style.position = 'fixed'
      textArea.style.left = '-999999px'
      textArea.style.top = '-999999px'
      document.body.appendChild(textArea)
      textArea.focus()
      textArea.select()
      try {
        document.execCommand('copy')
      } catch (e) {
        // Silent fail - user will notice if paste doesn't work
      }
      document.body.removeChild(textArea)
    }
  }
})

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}
