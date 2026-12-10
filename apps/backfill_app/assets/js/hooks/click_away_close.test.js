// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"
import ClickAwayClose from "./click_away_close"

describe("detail pane click-away", () => {
  let hook

  beforeEach(() => {
    document.body.innerHTML = `
      <section id="detail" data-on-click-away="close-detail"><input id="record-field" /></section>
      <button id="assistant-launcher"><span id="launcher-icon"></span></button>
      <div id="assistant-host"><aside id="assistant-panel">
        <textarea id="assistant-input"></textarea>
        <button id="assistant-send"><span id="send-icon"></span></button>
        <button id="assistant-attachment">Attach</button>
      </aside></div>
      <div role="dialog"><input id="modal-field" /></div>
      <div class="toast" role="alert"><button type="button" id="dismiss-flash">Close</button></div>
      <table><tbody><tr phx-click="select"><td id="other-record">Record</td></tr></tbody></table>
      <div id="outside"></div>`
    hook = {el: document.querySelector("#detail"), liveSocket: {execJS: vi.fn()}}
    ClickAwayClose.mounted.call(hook)
  })

  afterEach(() => {
    ClickAwayClose.destroyed.call(hook)
    document.body.innerHTML = ""
  })

  it.each(["assistant-input", "send-icon", "assistant-attachment", "launcher-icon"])(
    "keeps the selected record open when interacting with %s", id => {
      const target = document.getElementById(id)
      target.dispatchEvent(new MouseEvent("pointerdown", {bubbles: true}))
      target.focus()
      expect(hook.liveSocket.execJS).not.toHaveBeenCalled()
    }
  )

  it.each(["record-field", "modal-field", "other-record", "dismiss-flash"])("keeps the pane open on %s", id => {
    document.getElementById(id).dispatchEvent(new MouseEvent("pointerdown", {bubbles: true}))
    expect(hook.liveSocket.execJS).not.toHaveBeenCalled()
  })

  it("still closes on an unrelated outside click", () => {
    document.getElementById("outside").dispatchEvent(new MouseEvent("pointerdown", {bubbles: true}))
    expect(hook.liveSocket.execJS).toHaveBeenCalledWith(hook.el, "close-detail")
  })

  it("keeps the pane open when selecting a journal line account from its portal", () => {
    const source = document.createElement("template")
    source.id = "line-account-0-dropdown-portal"
    hook.el.appendChild(source)
    document.body.insertAdjacentHTML("beforeend", `
      <div data-phx-teleported-src="${source.id}">
        <div role="listbox"><div role="option"><span>Office supplies</span></div></div>
      </div>`)
    const option = document.querySelector('[role="option"] span')

    option.dispatchEvent(new MouseEvent("pointerdown", {bubbles: true}))
    expect(hook.liveSocket.execJS).not.toHaveBeenCalled()

    // A dropdown owned by another part of the page is a genuine outside click.
    document.getElementById("outside").appendChild(source)
    option.dispatchEvent(new MouseEvent("pointerdown", {bubbles: true}))
    expect(hook.liveSocket.execJS).toHaveBeenCalledWith(hook.el, "close-detail")
  })

  it("removes its global listener when the pane is destroyed", () => {
    ClickAwayClose.destroyed.call(hook)
    document.getElementById("outside").dispatchEvent(new MouseEvent("pointerdown", {bubbles: true}))
    expect(hook.liveSocket.execJS).not.toHaveBeenCalled()
  })
})
