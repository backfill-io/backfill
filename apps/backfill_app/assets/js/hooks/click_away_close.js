// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

// ClickAwayClose Hook - like phx-click-away but ignores clicks on table rows
// and modals. Chat stays interactive without dismissing the selected record.
const ClickAwayClose = {
  mounted() {
    this._onPointerDown = (e) => {
      if (this.el.contains(e.target)) return
      // LiveView renders floating picker options under <body> and keeps their
      // source template in the pane that opened them.
      const sourceId = e.target.closest("[data-phx-teleported-src]")?.dataset.phxTeleportedSrc
      if (sourceId && this.el.contains(document.getElementById(sourceId))) return
      if (e.target.closest("#assistant-host, #assistant-launcher")) return
      if (e.target.closest("tr[phx-click]")) return
      if (e.target.closest('[role="dialog"], .toast[role="alert"]')) return

      const encoded = this.el.dataset.onClickAway
      if (encoded) {
        this.liveSocket.execJS(this.el, encoded)
      }
    }
    window.addEventListener("pointerdown", this._onPointerDown)
  },
  destroyed() {
    window.removeEventListener("pointerdown", this._onPointerDown)
  }
}

export default ClickAwayClose
