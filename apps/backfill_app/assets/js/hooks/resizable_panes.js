// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

// The first pane gets a percentage width on desktop. Mobile layouts are
// controlled by the view, and each split can keep its own saved width.
const FULL_WIDTH_PCT = 100
const DEFAULT_PCT = 45
const MIN_PCT = 25
const MAX_PCT = 75
const DESKTOP_MQ = "(min-width: 1024px)"

const ResizablePanes = {
  mounted() {
    this.firstPane = this.el.querySelector("[data-pane]")
    this.handle = this.el.querySelector('[data-resize-handle]')
    if (!this.firstPane || !this.handle) return

    this.storageKey = this.el.dataset.resizeStorageKey
    const stored = Number(localStorage.getItem(this.storageKey))
    this.pct = Number.isFinite(stored) && stored >= MIN_PCT && stored <= MAX_PCT
      ? stored
      : DEFAULT_PCT

    this.mq = window.matchMedia(DESKTOP_MQ)
    this.applyWidth = () => {
      if (this.mq.matches) {
        this.firstPane.style.width = `${this.pct}%`
        this.firstPane.style.flex = "none"
        this.handle.setAttribute("aria-valuemin", MIN_PCT)
        this.handle.setAttribute("aria-valuemax", MAX_PCT)
        this.handle.setAttribute("aria-valuenow", Math.round(this.pct))
      } else {
        this.firstPane.style.width = ""
        this.firstPane.style.flex = ""
      }
    }
    this.setWidth = pct => {
      this.pct = Math.max(MIN_PCT, Math.min(MAX_PCT, pct))
      this.applyWidth()
    }
    const saveWidth = () => localStorage.setItem(this.storageKey, String(Math.round(this.pct * 10) / 10))
    this.applyWidth()
    this.onMqChange = () => this.applyWidth()
    this.mq.addEventListener("change", this.onMqChange)

    this.onPointerDown = (e) => {
      if (!this.mq.matches || this.pointerId != null) return
      if (e.button !== 0 && e.pointerType === "mouse") return
      e.preventDefault()
      this.handle.setPointerCapture(e.pointerId)
      document.body.style.cursor = "col-resize"
      document.body.style.userSelect = "none"

      this.pointerId = e.pointerId
    }
    this.onPointerMove = e => {
      if (this.pointerId == null || this.pointerId !== e.pointerId) return
      const rect = this.el.getBoundingClientRect()
      this.setWidth((e.clientX - rect.left) / rect.width * FULL_WIDTH_PCT)
    }
    this.endDrag = () => {
      if (this.pointerId == null) return
      if (this.handle.hasPointerCapture(this.pointerId)) this.handle.releasePointerCapture(this.pointerId)
      this.pointerId = null
      document.body.style.cursor = ""
      document.body.style.userSelect = ""
      saveWidth()
    }

    this.onDoubleClick = () => {
      if (!this.mq.matches) return
      this.setWidth(DEFAULT_PCT)
      saveWidth()
    }
    this.onKeyDown = e => {
      if (!this.mq.matches || !["ArrowLeft", "ArrowRight"].includes(e.key)) return
      e.preventDefault()
      this.setWidth(this.pct + (e.key === "ArrowLeft" ? -2 : 2))
      saveWidth()
    }

    this.handle.addEventListener("pointerdown", this.onPointerDown)
    this.handle.addEventListener("pointermove", this.onPointerMove)
    this.handle.addEventListener("lostpointercapture", this.endDrag)
    this.handle.addEventListener("dblclick", this.onDoubleClick)
    this.handle.addEventListener("keydown", this.onKeyDown)
  },
  updated() {
    // LiveView DOM morphing strips inline styles set by JS. Re-apply after
    // each server patch so the chosen pane width survives data changes.
    this.firstPane = this.el.querySelector("[data-pane]")
    if (this.firstPane && this.mq) this.applyWidth()
  },
  destroyed() {
    if (!this.mq) return
    this.endDrag()
    this.mq.removeEventListener("change", this.onMqChange)
    this.handle.removeEventListener("pointerdown", this.onPointerDown)
    this.handle.removeEventListener("pointermove", this.onPointerMove)
    this.handle.removeEventListener("lostpointercapture", this.endDrag)
    this.handle.removeEventListener("dblclick", this.onDoubleClick)
    this.handle.removeEventListener("keydown", this.onKeyDown)
  }
}

export default ResizablePanes
