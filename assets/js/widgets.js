// The widgets overlay (JosephWeb.WidgetsComponent) and the times on its
// cards (JosephWeb.WidgetComponents).

import {duration} from "./hooks"
import {whenText} from "./widget_time"
import {dropIndex, moves} from "./widget_arrange"
import {layer} from "./viewers.js"

// The overlay: a dialog over the page that the widgets button in the
// header opens. The server decides when it is open, and it is only in the
// page while it is. The style sheet places it: under the header on a wide
// screen, a sheet from the bottom on a phone. This hook moves the focus to
// its title when it opens, and gives the focus back to the button when it
// closes, unless the user has put the focus somewhere else meanwhile.
//
// In Arrange mode a card that moves is drawn again in its new place, which
// takes the focus from the button that moved it, so after each change the
// server says where the focus goes (`widgets:focus`).
//
// Back in the Android app and a phone browser's back gesture close it
// (viewers.js).
export const WidgetsPanel = {
  mounted() {
    this.release = layer(() => document.getElementById("widgets-close")?.click())
    this.button = document.getElementById(this.el.dataset.anchor)
    document.getElementById("widgets-title")?.focus({preventScroll: true})
    this.handleEvent("widgets:focus", ({to}) => {
      const target = to && document.querySelector(to)
      if (!target) return
      target.focus({preventScroll: true})
      this.reveal(target)
    })
  },

  // Scrolls the cards, and only them, so that `target` is in view.
  reveal(target) {
    const body = document.getElementById("widgets-body")
    if (!body?.contains(target)) return
    const room = body.getBoundingClientRect()
    const box = target.getBoundingClientRect()
    if (box.top < room.top) body.scrollTop -= room.top - box.top + 8
    else if (box.bottom > room.bottom) body.scrollTop += Math.min(box.bottom - room.bottom + 8, box.top - room.top - 8)
  },

  destroyed() {
    this.release?.()
    const active = document.activeElement
    const lost = !active || active === document.body || !active.isConnected
    if (lost && this.button?.isConnected) this.button.focus({preventScroll: true})
  },
}

// A time on a card, counted in the browser from `datetime`: "in 3 d 4 h"
// or "2 h 05 min ago", or with data-style="countdown", "3 d 4 h to go"
// and "Reached". relative/3 on the server writes the same words for the
// page as it first arrives. The text is worked out again from the clock
// each minute and when the tab is shown again.
export const WidgetTime = {
  mounted() {
    this.wake = () => document.visibilityState === "visible" && this.show()
    document.addEventListener("visibilitychange", this.wake)
    this.show()
  },
  updated() {
    this.show()
  },
  destroyed() {
    clearTimeout(this.timer)
    document.removeEventListener("visibilitychange", this.wake)
  },
  show() {
    clearTimeout(this.timer)
    const at = new Date(this.el.dateTime)
    if (isNaN(at)) return
    const seconds = Math.round((at - new Date()) / 1000)
    this.el.textContent = whenText(seconds, this.el.dataset.style, duration)
    this.el.title = at.toLocaleString()
    this.timer = setTimeout(() => this.show(), seconds < 60 && seconds > -60 ? 1000 : 60000)
  },
}

// Arrange mode's dragging, on a desktop: a card is dragged by its grip and
// dropped before or after another, and the server is told its new place
// among the shown cards (`move_to`). The grip is drawn only for a fine
// pointer (app.css), since on a touch screen a drag fights the scroll; the
// move buttons on each card do the same from the keyboard and on a phone.
export const WidgetsArrange = {
  mounted() {
    this.dragged = null
    this.listen("dragstart", event => this.start(event))
    this.listen("dragover", event => this.over(event))
    this.listen("dragleave", event => this.leave(event))
    this.listen("drop", event => this.drop(event))
    this.listen("dragend", () => this.end())
  },
  destroyed() {
    for (const [type, handler] of this.handlers || []) this.el.removeEventListener(type, handler)
  },
  listen(type, handler) {
    this.handlers = this.handlers || []
    this.handlers.push([type, handler])
    this.el.addEventListener(type, handler)
  },
  cards() {
    return [...this.el.querySelectorAll(":scope > [data-widget]")]
  },
  start(event) {
    const grip = event.target.closest?.("[data-drag-handle]")
    const card = grip?.closest("[data-widget]")
    if (!card) return
    this.dragged = card.dataset.widget
    event.dataTransfer.effectAllowed = "move"
    event.dataTransfer.setData("text/plain", this.dragged)
    event.dataTransfer.setDragImage(card, 24, 24)
    card.classList.add("widget-dragging")
  },
  // Before or after the card under the pointer: by the middle of its width
  // when the grid has two columns and the card takes one, else by the
  // middle of its height.
  place(event) {
    const card = event.target.closest?.("[data-widget]")
    if (!card || !this.el.contains(card)) return null
    const rect = card.getBoundingClientRect()
    const columns = getComputedStyle(this.el).gridTemplateColumns.split(" ").length
    const across = columns > 1 && card.dataset.size === "half"
    const after = across
      ? event.clientX > rect.left + rect.width / 2
      : event.clientY > rect.top + rect.height / 2
    return {card, after, axis: across ? "x" : "y"}
  },
  over(event) {
    if (!this.dragged) return
    const place = this.place(event)
    if (!place) return
    event.preventDefault()
    event.dataTransfer.dropEffect = "move"
    this.clearMarks(place.card)
    if (place.card.dataset.widget !== this.dragged) {
      place.card.dataset.drop = place.after ? "after" : "before"
      place.card.dataset.dropAxis = place.axis
    }
  },
  leave(event) {
    const card = event.target.closest?.("[data-widget]")
    if (card && !card.contains(event.relatedTarget)) {
      delete card.dataset.drop
      delete card.dataset.dropAxis
    }
  },
  drop(event) {
    if (!this.dragged) return
    const place = this.place(event)
    if (!place) return
    event.preventDefault()
    const order = this.cards().map(card => card.dataset.widget)
    const index = dropIndex(order, this.dragged, place.card.dataset.widget, place.after)
    const id = this.dragged
    this.end()
    if (moves(order, id, index)) this.pushEventTo(this.el.dataset.target, "move_to", {id, index})
  },
  end() {
    this.dragged = null
    this.clearMarks()
    for (const card of this.cards()) card.classList.remove("widget-dragging")
  },
  clearMarks(except) {
    for (const card of this.cards()) {
      if (card === except) continue
      delete card.dataset.drop
      delete card.dataset.dropAxis
    }
  },
}

// "Ask Joseph about this" on a widget's card: the server closes the
// overlay and sends `widgets:ask` with a line that names the widget. On
// the conversation page it goes in the message box; on any other page the
// app goes to the conversation first, which a live navigation does without
// leaving this script, and puts it there once the page is drawn. Nothing
// is sent: the user finishes the message and sends it.
let asking = null

function askInBox(text) {
  const box = document.getElementById("message-body")
  if (!box) return false
  box.dispatchEvent(new CustomEvent("joseph:insert", {detail: {text}}))
  return true
}

window.addEventListener("phx:widgets:ask", ({detail}) => {
  if (!detail?.text || askInBox(detail.text)) return
  asking = detail.text
  window.liveSocket?.js().navigate("/")
})

window.addEventListener("phx:page-loading-stop", () => {
  if (asking && askInBox(asking)) asking = null
})
