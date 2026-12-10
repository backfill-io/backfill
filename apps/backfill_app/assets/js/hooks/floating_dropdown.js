// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

// Positions a SearchableSelect dropdown with `position: fixed` so it escapes
// scroll-container overflow clipping (e.g. the line items grid).
//
// This hook runs on a dropdown rendered inside a <.portal target="body">, so
// the element is already a direct child of <body>. That sidesteps ancestor
// stacking contexts (e.g. sticky frozen grid cells with z-index) that would
// otherwise trap the dropdown behind sibling rows.
//
// The anchor element (the input trigger) is identified via `data-anchor-id`;
// we measure its viewport rect and write top/left/width onto this element
// every time the layout could shift (window scroll, resize, and any ancestor
// scroll of the anchor).
const FloatingDropdown = {
  mounted() {
    const anchorId = this.el.dataset.anchorId
    const anchor = anchorId && document.getElementById(anchorId)
    if (!anchor) return

    this.anchor = anchor

    this.reposition = () => {
      const rect = this.anchor.getBoundingClientRect()
      const gap = 4
      const menuWidth = Math.max(rect.width, 240)
      const viewportH = window.innerHeight
      const spaceBelow = viewportH - rect.bottom
      const spaceAbove = rect.top
      const menuHeight = Math.min(this.el.offsetHeight || 240, 240)
      const openUp = spaceBelow < menuHeight && spaceAbove > spaceBelow

      this.el.style.left = `${rect.left}px`
      this.el.style.width = `${menuWidth}px`
      if (openUp) {
        this.el.style.top = `${rect.top - menuHeight - gap}px`
      } else {
        this.el.style.top = `${rect.bottom + gap}px`
      }
    }

    this.scrollAncestors = []
    let node = this.anchor.parentElement
    while (node && node !== document.body) {
      const style = getComputedStyle(node)
      if (/(auto|scroll|overlay)/.test(style.overflow + style.overflowY + style.overflowX)) {
        this.scrollAncestors.push(node)
      }
      node = node.parentElement
    }

    // Initial layout may not be settled yet — run once now and once on next
    // frame so our offsetHeight read lands after the dropdown has painted.
    this.reposition()
    this.rafId = requestAnimationFrame(this.reposition)

    window.addEventListener("scroll", this.reposition, {passive: true, capture: true})
    window.addEventListener("resize", this.reposition, {passive: true})
    this.scrollAncestors.forEach(n => n.addEventListener("scroll", this.reposition, {passive: true}))
  },
  updated() {
    this.reposition && this.reposition()
  },
  destroyed() {
    if (this.rafId) cancelAnimationFrame(this.rafId)
    if (!this.reposition) return
    window.removeEventListener("scroll", this.reposition, {capture: true})
    window.removeEventListener("resize", this.reposition)
    this.scrollAncestors.forEach(n => n.removeEventListener("scroll", this.reposition))
  }
}

export default FloatingDropdown
