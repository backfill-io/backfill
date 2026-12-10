// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"
import ResizablePanes from "./resizable_panes"

describe("resizable desktop panes", () => {
  const storageKey = "trial-balance-accounts-pane-pct"
  let hook, accountPane, handle, media

  function mount() {
    const el = document.querySelector("main")
    el.getBoundingClientRect = () => ({left: 100, width: 1000})
    accountPane = el.querySelector("[data-pane]")
    handle = el.querySelector("[data-resize-handle]")
    // jsdom doesn't implement native pointer capture.
    handle.setPointerCapture = vi.fn()
    handle.hasPointerCapture = () => false
    hook = Object.assign(Object.create(ResizablePanes), {el})
    hook.mounted()
  }

  function pointer(type, x) {
    const event = new MouseEvent(type, {button: 0, clientX: x})
    Object.assign(event, {pointerId: 1, pointerType: "mouse"})
    handle.dispatchEvent(event)
  }

  beforeEach(() => {
    document.body.innerHTML = `<main data-resize-storage-key="${storageKey}">
      <section data-pane="accounts"></section><div data-resize-handle></div><aside></aside>
    </main>`
    media = Object.assign(new EventTarget(), {matches: true})
    vi.stubGlobal("matchMedia", () => media)
  })

  afterEach(() => {
    hook.destroyed()
    vi.unstubAllGlobals()
    localStorage.clear()
    document.body.innerHTML = ""
  })

  it("grows Account Activity by dragging left and restores that width after a patch or remount", () => {
    localStorage.setItem("fullscreen-editor-form-pane-pct", "62")
    mount()
    expect(accountPane.style.width).toBe("45%")
    pointer("pointerdown", 550)
    pointer("pointermove", 400)
    expect(accountPane.style.width).toBe("30%")
    pointer("lostpointercapture", 400)
    pointer("pointermove", 800)
    expect(localStorage.getItem(storageKey)).toBe("30")
    expect(document.body.style.cursor).toBe("")

    accountPane.removeAttribute("style")
    hook.updated()
    expect(accountPane.style.width).toBe("30%")
    hook.destroyed()
    mount()
    expect(accountPane.style.width).toBe("30%")
    expect(localStorage.getItem("fullscreen-editor-form-pane-pct")).toBe("62")
  })

  it("supports keyboard resizing, bounds and reset, and releases the width on small screens", () => {
    localStorage.setItem(storageKey, "26")
    mount()
    handle.dispatchEvent(new KeyboardEvent("keydown", {key: "ArrowLeft"}))
    expect(handle.getAttribute("aria-valuenow")).toBe("25")
    handle.dispatchEvent(new KeyboardEvent("keydown", {key: "ArrowRight"}))
    expect(accountPane.style.width).toBe("27%")
    media.matches = false
    media.dispatchEvent(new Event("change"))
    expect(accountPane.style.width).toBe("")
    expect(accountPane.style.flex).toBe("")
    handle.dispatchEvent(new KeyboardEvent("keydown", {key: "ArrowRight"}))
    media.matches = true
    media.dispatchEvent(new Event("change"))
    expect(accountPane.style.width).toBe("27%")
    handle.dispatchEvent(new MouseEvent("dblclick"))
    expect(localStorage.getItem(storageKey)).toBe("45")
  })
})
