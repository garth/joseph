// Small hooks for the dashboard and session pages.

import {withAsk} from "./widget_arrange"
import {viewers} from "./viewers"
import {ListMotion} from "./list_motion.js"
import {restoreReply, reveal} from "./reply.js"
import {heldFlag} from "./ptt.js"
import {loginsSeen} from "./logins_seen.js"
import {atPageEnd, holdsEnd, inSight, joined, moved, shifted} from "./place.js"

// Keeps a scrolling list at its end as items arrive, unless the reader
// has scrolled back to look at something. It also stays at its end when
// the list itself changes height, as it does when an on-screen keyboard
// opens, so the newest item is not left behind the keyboard.
//
// While the reader is scrolled back, the button named by data-jump (see
// jump_to_end/1) shows, with a count of the items that have arrived
// since. Items marked data-own are the reader's own and are not counted.
//
// A list with data-motion (the conversation) also animates what a live
// change adds or takes away, as the task list does (`ListMotion`, in
// list_motion.js), and while it is at its end it follows an item that
// grows in, so the item stays in sight as it opens.
//
// An item can also change size after it has come in: a picture loads, or
// a reaction is added. While the list is at its end it watches every item
// and keeps to the end as one grows.
//
// A list drawn a page at a time (the conversation, `data-earlier`) has a
// line at its head that loads the items before the first (`[id$=earlier]
// button`). The hook presses it as the reader comes near it, so they
// seldom reach it. Items that arrive above the ones already there are not
// new, and the reader is kept where they are as they come in: the first
// item that was there stays where it stood on the screen. The hook notes
// where that item stands after everything that can move it (a scroll, a
// change of size, a patch), since a patch has already taken items away by
// the time the hook is told of it.
//
// A page that lost its connection is drawn again when it joins, and an
// item that changed height meanwhile moves the ones after it. So for a
// reader who is not at the end the hook also notes the item in sight, and
// at each join puts it back where it stood (place.js). It writes the
// scroll position only when the item has moved: a write stops a scroll
// that is under way, such as the way to an item a quote leads to.
//
// A reply's quote that leads to an item the page has not loaded asks for
// it (`joseph:show-message` from reply.js), the server loads back to it
// and answers with `messages:show`, and the list goes to the item, or
// follows the quote's link when the server says it has none to show.

// Whether a child of the list is one of its items: not a copy of one that
// is leaving, and not the empty line or the line that loads earlier ones.
const isItem = (el) => !!el.id && !("ghost" in el.dataset) && !el.hasAttribute("data-motion-skip")

// How near the head of the list, in heights of the list, the reader comes
// before the items before it are asked for.
const EARLIER_WITHIN = 1.5

export const ScrollBottom = {
  mounted() {
    if ("motion" in this.el.dataset) this.motion = new ListMotion(this.el, {name: "message"})
    this.atEnd = true
    this.jumping = false
    this.unseen = 0
    this.seen = new Set()
    this.filter = this.el.dataset.filter
    this.fresh()
    joined(this)

    const jump = document.getElementById(this.el.dataset.jump)
    this.button = jump && jump.querySelector("button")
    this.count = jump && jump.querySelector("[data-count]")
    if (this.button) this.button.addEventListener("click", () => this.jump())

    this.height = this.el.clientHeight
    this.el.addEventListener("scroll", () => {
      // A change of height moves the end and fires this too. That is not
      // the reader scrolling back, so it is left to the observer below.
      if (this.el.clientHeight !== this.height) return
      this.scrolled()
      this.mark()
      this.earlier()
    })
    // Whether the focus is on the line that loads earlier items. Each
    // page that comes takes the line away and puts a new one first, and
    // the focus must not be lost with the old one.
    this.onLine = false
    this.el.addEventListener("focusin", (event) => {
      this.onLine = event.target instanceof Element && !!event.target.closest('[id$="earlier"]')
    })
    this.el.addEventListener("focusout", (event) => {
      if (event.relatedTarget) this.onLine = false
    })
    // A reply's quote asks for an item that is not on the page.
    this.wanted = new Map()
    this.el.addEventListener("joseph:show-message", (event) => this.ask(event))
    if (typeof this.handleEvent === "function") {
      this.handleEvent("messages:show", (answer) => this.answered(answer))
    }
    // A jump in progress ends when it arrives or the reader takes over.
    for (const name of ["scrollend", "wheel", "touchmove"]) {
      this.el.addEventListener(name, (event) => this.landed(event), {passive: true})
    }
    this.resized = new ResizeObserver(() => {
      this.height = this.el.clientHeight
      if (this.atEnd) this.toEnd()
      else this.scrolled()
      this.mark()
    })
    this.resized.observe(this.el)
    this.items = new Set()
    this.itemResized = new ResizeObserver(() => {
      if (this.atEnd && !this.jumping) this.toEnd()
      this.mark()
    })
    this.watchItems()
    // What floats over the list's ends grew or shrank (underlay.js), and
    // the list's padding with it. The room for the "Working" line slides
    // in and out (app.css), so the list follows its end while it does.
    this.underlay = () => {
      if (this.atEnd) this.follow([])
      this.mark()
    }
    window.addEventListener("joseph:underlay", this.underlay)
    this.toEnd()
    this.mark()
  },
  updated() {
    const moving = this.motion ? this.motion.update() : []
    const again = joined(this)
    this.watchItems()
    // A new filter, or none, is a list read afresh: it starts at its end,
    // and nothing in it counts as new.
    if (this.el.dataset.filter !== this.filter) {
      this.filter = this.el.dataset.filter
      this.seen = new Set()
      this.fresh()
      this.unseen = 0
      this.atEnd = true
      this.jumping = false
      this.show()
      this.toEnd()
      return
    }
    const {fresh, above} = this.fresh()
    if (this.atEnd) {
      this.follow(moving)
    } else {
      if (again) this.keepPlace(shifted(this.sight, this.el.scrollTop))
      else if (above > 0) this.keepPlace(moved(this.place))
      if (fresh > 0) {
        this.unseen += fresh
        this.show()
      }
    }
    if (above > 0) this.keepFocus()
    this.mark()
    // The earlier items came, or there are no more. Still near the head,
    // as after a short page, the next ones are asked for without waiting
    // for another scroll.
    if (above > 0 || this.el.dataset.earlier !== "true") {
      this.asking = false
      this.earlier()
    }
  },
  // The socket came back, so a press that went unanswered may be made
  // again.
  reconnected() {
    this.asking = false
  },
  destroyed() {
    this.resized.disconnect()
    this.itemResized.disconnect()
    window.removeEventListener("joseph:underlay", this.underlay)
    clearTimeout(this.timer)
    clearTimeout(this.askTimer)
    clearTimeout(this.goTimer)
    cancelAnimationFrame(this.following)
    if (this.motion) this.motion.destroy()
  },
  // Watches the items in the list for a change of size, and lets go of
  // the ones that have left. Ghosts keep their size as they shrink away.
  watchItems() {
    for (const item of this.items) {
      if (item.parentNode !== this.el) {
        this.itemResized.unobserve(item)
        this.items.delete(item)
      }
    }
    for (const item of this.el.children) {
      if (this.items.has(item) || "ghost" in item.dataset) continue
      this.items.add(item)
      this.itemResized.observe(item)
    }
  },
  // Counts the items that were not here before. It goes by id, so an item
  // that is patched, or sent again after a reconnect, is not counted twice.
  // A copy of an item that is leaving (`data-ghost`) is not an item. Items
  // that stand above the first one that was here are earlier ones the list
  // has loaded (`above`), and are not new.
  fresh() {
    const items = Array.from(this.el.children).filter(isItem)
    const first = items.findIndex((item) => this.seen.has(item.id))
    let fresh = 0
    let above = 0
    items.forEach((item, index) => {
      if (this.seen.has(item.id)) return
      this.seen.add(item.id)
      if (index < first) above += 1
      else if (!("own" in item.dataset)) fresh += 1
    })
    return {fresh, above}
  },
  // Notes where the first item stands on the screen, for the items that
  // go in above it, and for a reader who is not at the end the item in
  // sight, for a join.
  mark() {
    let first = this.el.firstElementChild
    while (first && !isItem(first)) first = first.nextElementSibling
    this.place = first ? {el: first, top: first.getBoundingClientRect().top} : null
    this.sight = this.atEnd ? null : inSight(this.el, this.el.getBoundingClientRect().top, this.el.scrollTop)
  },
  // After items were added above, or the page joined again: the item that
  // was noted is put back where it stood on the screen. Chromium and
  // Firefox keep a scrolled list in place themselves when items go in
  // above and the item has then not moved; WebKit does not, and nor does
  // any browser for a list scrolled to its very top, or for a join. The
  // list is scrolled by as much as the item has moved (`by`), and is left
  // alone when that is nothing, so that a scroll under way goes on.
  keepPlace(by) {
    if (by) this.el.scrollTop += by
  },
  // The reader pressed the line with the keyboard and it was replaced:
  // the focus goes to the new line, or to the list when the last page has
  // come and there is no line, without scrolling to either.
  keepFocus() {
    const active = document.activeElement
    if (!this.onLine || (active && active !== document.body)) return
    const line = this.el.querySelector(':scope > [id$="earlier"] button')
    ;(line || this.el).focus({preventScroll: true})
  },
  // Presses the line that loads earlier items when the reader is near the
  // head of the list. The line is pressed and not the list: LiveView holds
  // back patches to the element an event came from until it is answered,
  // which for the list would mean a copy of every item.
  earlier() {
    if (this.el.dataset.earlier !== "true" || this.asking) return
    if (this.el.scrollTop > this.el.clientHeight * EARLIER_WITHIN) return
    const line = this.el.querySelector(':scope > [id$="earlier"] button')
    if (!line || typeof this.js !== "function") return
    this.asking = true
    // A press that is never answered does not hold the next one back.
    clearTimeout(this.askTimer)
    this.askTimer = setTimeout(() => (this.asking = false), 5000)
    this.js().push(line, "earlier", {value: {by: "scroll"}})
  },
  // A reply's quote wants an item that is not on the page. A list that
  // has earlier items to load takes the request (the event is cancelled,
  // and reply.js then does not follow the link) and asks the server.
  ask(event) {
    if (this.el.dataset.earlier !== "true" || typeof this.js !== "function") return
    const {id, seq, href} = event.detail
    event.preventDefault()
    this.wanted.set(seq, {id, href})
    this.js().push(event.target, "show_message", {value: {seq}})
  },
  // The server's answer, which comes after its patch: the item is on the
  // page now, or the filter does not show it and the link leads to it.
  answered({seq, shown}) {
    const wanted = this.wanted.get(seq)
    if (!wanted) return
    this.wanted.delete(seq)
    const target = shown && document.getElementById(wanted.id)
    if (target) {
      // The list leaves its end for the item. For the first moments of the
      // way there it is still near the end, and must not be taken for a
      // list that is at it, or the next change of size would pull it back.
      this.atEnd = false
      this.going = true
      this.goFrom = this.el.scrollTop
      clearTimeout(this.goTimer)
      this.goTimer = setTimeout(() => this.landed(), 1500)
      this.show()
      reveal(target)
    } else {
      window.location.assign(wanted.href)
    }
  },
  scrolled() {
    // While the list follows an item that grows in, the end moves on
    // between a scroll and its event: only a scroll back from where the
    // list was put leaves the end.
    if (this.going) return
    const following = this.following != null && this.el.scrollTop >= this.placed - 1
    const atEnd = following || this.endTop() - this.el.scrollTop < 40
    // On the way down the list is not at its end yet, but it is meant to be.
    if (this.jumping && !atEnd) return
    this.jumping = false
    this.atEnd = atEnd
    if (atEnd) this.unseen = 0
    this.show()
  },
  jump() {
    const still = window.matchMedia("(prefers-reduced-motion: reduce)").matches
    this.atEnd = true
    this.unseen = 0
    this.jumping = !still
    this.show()
    this.el.scrollTo({top: this.el.scrollHeight, behavior: still ? "auto" : "smooth"})
    // For browsers without scrollend.
    clearTimeout(this.timer)
    this.timer = setTimeout(() => this.landed(), 1500)
  },
  // The end of a scroll the hook began: a jump to the end, or the way to
  // an item a reply's quote leads to.
  landed(event) {
    if (!this.jumping && !this.going) return
    // A scroll that ended where the way to an item began was an earlier
    // one, such as the list keeping to its end as the items came in.
    const stale = event && event.type === "scrollend" && Math.abs(this.el.scrollTop - this.goFrom) < 2
    if (this.going && stale) return
    this.jumping = false
    this.going = false
    this.scrolled()
  },
  // The button as it should now be. It is written only when that differs
  // from what it shows: a scroll calls this for every event, and a write
  // that changes nothing still makes the browser look at the page again.
  show() {
    if (!this.button) return
    const shown = `${this.atEnd}:${this.unseen}`
    if (shown === this.shown) return
    this.shown = shown
    const focused = document.activeElement === this.button
    const label = this.button.dataset.label
    const text = this.unseen > 0 ? `${label}, ${this.unseen} new` : label
    this.button.inert = this.atEnd
    this.button.setAttribute("aria-label", text)
    this.button.title = text
    this.count.hidden = this.unseen === 0
    this.count.textContent = this.unseen > 99 ? "99+" : `${this.unseen}`
    // A hidden button cannot keep the focus, so the list takes it.
    if (focused && this.atEnd) this.el.focus({preventScroll: true})
  },
  toEnd() {
    this.el.scrollTop = this.endTop()
  },
  // The scroll position of the list's end. While the last item grows in or
  // shrinks away, a negative margin takes its room back but its whole box
  // still counts towards scrollHeight, so the end is where the items' flow
  // ends, with the list's padding after it.
  endTop() {
    const max = this.el.scrollHeight - this.el.clientHeight
    const last = this.el.lastElementChild
    if (!this.motion || !last || last.getAnimations().length === 0) return max
    const list = getComputedStyle(this.el)
    const px = (value) => parseFloat(value) || 0
    const flowEnd =
      last.getBoundingClientRect().bottom +
      px(getComputedStyle(last).marginBottom) -
      this.el.getBoundingClientRect().top -
      px(list.borderTopWidth) +
      this.el.scrollTop
    return Math.max(0, Math.min(max, flowEnd + px(list.paddingBottom) - this.el.clientHeight))
  },
  // Goes to the end, and stays there frame by frame while the animations
  // run, since an item growing in moves the end with it. It stops when the
  // reader scrolls back or a jump begins.
  //
  // It follows every animation of the list's items that is still running,
  // not only those this patch started: LiveView often patches again while
  // an item grows in, and a patch with nothing new to animate must not end
  // the follow early. Once nothing moves, the last step goes to the end
  // itself, which is where the last item's whole box ends. The list's own
  // padding sliding (the room for the "Working" line) moves the end too.
  follow(animations) {
    cancelAnimationFrame(this.following)
    this.following = null
    const prefix = this.motion ? `${this.motion.name}-` : null
    const moving = (run) => run.playState === "running" || run.pending
    const running = () =>
      animations.some(moving) ||
      this.el.getAnimations().some(moving) ||
      (prefix !== null &&
        Array.from(this.el.children).some((item) =>
          item.getAnimations().some((run) => run.id.startsWith(prefix) && moving(run)),
        ))
    const step = () => {
      this.following = null
      if (!this.atEnd || this.jumping) return
      this.toEnd()
      this.placed = this.el.scrollTop
      if (running()) this.following = requestAnimationFrame(step)
    }
    step()
  },
}

// Shows a time in the reader's own time zone. The server renders UTC.
// The History page scrolls to the message a search hit leads to
// (`data-target` names its element) and marks it until the reader moves
// on. The header floats over the page, so the message keeps clear of it
// (`scroll-mt-24`).
//
// A page that joins again keeps the message in sight where it stood, as
// the conversation does (place.js). The message is noted at each scroll
// and each change. A reader at the end of a page that holds its
// conversation's last message is there for what comes, so that page goes
// to its new end, as long as it still holds the end. At the bottom of an
// earlier part of the conversation the message in sight is kept like any
// other. Nothing is written when nothing has moved, since a write stops
// a scroll that is under way, such as the one to the target.
export const ScrollTarget = {
  mounted() {
    joined(this)
    this.go()
    this.scrolled = () => this.mark()
    window.addEventListener("scroll", this.scrolled, {passive: true})
    this.mark()
  },
  updated() {
    this.go()
    if (joined(this)) this.keepPlace()
    this.mark()
  },
  destroyed() {
    window.removeEventListener("scroll", this.scrolled)
  },
  mark() {
    this.atEnd = holdsEnd(this.el) && atPageEnd()
    this.place = inSight(this.el, 0, document.scrollingElement.scrollTop)
  },
  keepPlace() {
    const page = document.scrollingElement
    if (this.atEnd && holdsEnd(this.el)) {
      if (page.scrollHeight - page.scrollTop - page.clientHeight >= 1) window.scrollTo(0, page.scrollHeight)
      return
    }
    const by = shifted(this.place, page.scrollTop)
    if (by) window.scrollBy(0, by)
  },
  go() {
    const id = this.el.dataset.target
    if (!id || id === this.done) return
    const target = document.getElementById(id)
    if (!target) return
    this.done = id
    const reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches
    target.scrollIntoView({block: "center", behavior: reduce ? "auto" : "smooth"})
  },
}

export const LocalTime = {
  mounted() {
    this.show()
  },
  updated() {
    this.show()
  },
  show() {
    const time = new Date(this.el.dateTime)
    if (isNaN(time)) return
    const today = new Date().toDateString() === time.toDateString()
    const clock = time.toLocaleTimeString([], {hour: "2-digit", minute: "2-digit"})
    const day = time.toLocaleDateString([], {day: "numeric", month: "short"})
    this.el.title = time.toLocaleString()
    // `data-full` asks for the date and the time to the second in the text.
    this.el.textContent = "full" in this.el.dataset ? this.el.title : today ? clock : `${day} ${clock}`
  },
}

// A length of time in words: seconds in the first minute, then "12 min",
// "1 h 05 min" and "2 d 3 h". `duration_label/1` on the server writes
// the same, for the page as it first arrives.
export const duration = (seconds) => {
  const s = Math.max(Math.floor(seconds), 0)
  if (s < 60) return `${s} s`
  const m = Math.floor(s / 60)
  if (m < 60) return `${m} min`
  const h = Math.floor(m / 60)
  if (h < 24) return `${h} h ${String(m % 60).padStart(2, "0")} min`
  return `${Math.floor(h / 24)} d ${h % 24} h`
}

// How long a task has run. The server gives the start in `data-from` and,
// once the task has ended, the end in `data-to`, both as UTC instants.
// Without an end the text counts up here, each second in the first minute
// and each minute after that, with nothing sent by the server. Every tick
// works the time out again from the clock, so a tab that was asleep or a
// page that lost its connection is right again at once.
export const Elapsed = {
  mounted() {
    this.wake = () => document.visibilityState === "visible" && this.show()
    document.addEventListener("visibilitychange", this.wake)
    this.show()
  },
  updated() {
    this.show()
  },
  reconnected() {
    this.show()
  },
  destroyed() {
    clearTimeout(this.timer)
    document.removeEventListener("visibilitychange", this.wake)
  },
  show() {
    clearTimeout(this.timer)
    const from = new Date(this.el.dataset.from)
    if (isNaN(from)) return
    const to = this.el.dataset.to ? new Date(this.el.dataset.to) : null
    const ended = to && !isNaN(to)
    const elapsed = Math.max((ended ? to : new Date()) - from, 0)
    const seconds = Math.floor(elapsed / 1000)
    this.el.textContent = duration(seconds)
    this.el.dateTime = `PT${seconds}S`
    this.el.title = ended
      ? `Started ${from.toLocaleString()}, ended ${to.toLocaleString()}`
      : `Started ${from.toLocaleString()}`
    if (ended) return
    const step = elapsed < 60000 ? 1000 : 60000
    this.timer = setTimeout(() => this.show(), step - (elapsed % step) + 20)
  },
}

// The line on a task in a turn that has gone a while with no progress
// note. The server gives when the task was last heard of (data-since) and
// how long before the line shows (data-after); the count goes on here, so
// nothing is pushed as it ticks. The words match no_note_text/1.
export const NoteAge = {
  mounted() {
    this.show()
    this.timer = setInterval(() => this.show(), 30_000)
  },
  updated() {
    this.show()
  },
  destroyed() {
    clearInterval(this.timer)
  },
  show() {
    const since = new Date(this.el.dataset.since)
    const after = Number(this.el.dataset.after)
    if (isNaN(since) || isNaN(after)) return
    const age = Date.now() - since.getTime()
    const minutes = Math.max(Math.floor(age / 60_000), 0)
    const span = minutes < 60 ? `${minutes} min` : `${Math.floor(minutes / 60)} h ${minutes % 60} min`
    const text = this.el.querySelector("[data-role=age]")
    if (text) text.textContent = `No progress note for ${span}`
    this.el.hidden = age < after
  },
}

// The browser's time zone as an IANA name, such as America/Toronto. The
// server uses it for schedules the user asks for by the clock. A name
// says what an offset cannot: when the clocks change there.
export const timeZone = () => {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || null
  } catch (_error) {
    return null
  }
}

// Tells the server whether this page is on screen, so that it need not
// send a notification about something the user is looking at, and when
// the notice of other devices' logins has been on screen (logins_seen.js).
export const Visibility = {
  mounted() {
    const seen = loginsSeen(this)

    // The time zone goes with it, because the device may have changed
    // zone since the page connected.
    this.report = () => {
      this.pushEvent("visibility", {
        visible: document.visibilityState === "visible",
        time_zone: timeZone(),
      })
      seen()
    }
    document.addEventListener("visibilitychange", this.report)
    this.report()
  },
  reconnected() {
    this.report()
  },
  destroyed() {
    document.removeEventListener("visibilitychange", this.report)
  },
}

// A message box that takes several lines.
//
// With a keyboard, Enter sends and Shift+Enter starts a new line. On a
// touch screen the Return key starts a new line, because there is no Shift
// to hold there, and the send button sends. Ctrl+Enter and Cmd+Enter send
// on both.
//
// The box is one line tall when empty and grows with what is typed, up to
// data-max-lines lines, and scrolls inside itself beyond that. Its parent
// has phx-update="ignore", so a change from the server leaves the text, the
// cursor and the height alone. The server asks for the box to be cleared
// once it has taken the message.
//
// A box with data-keep remembers its text under that name, so a reload or
// a visit to another page does not lose what was being typed. Each tab
// keeps its own in session storage, so a reload brings back the text of
// that tab and not of another one. A copy also goes to local storage, under
// the name with ":shared" after it, for a tab that has none of its own (a
// new tab, or the Android app started again), which then starts with the
// text last typed in any tab. Only a change typed or made in a tab writes
// that copy: a tab that starts with it, or reconnects, leaves it as it is.
// When a tab's box empties (the message was sent) it takes the copy away
// only if it wrote it. Files chosen but not yet sent are not kept: a page
// cannot set a file input's files, and LiveView's upload starts only from
// one.
//
// A box whose form has a [data-stash] button can put its text aside as a
// stashed draft, with the button or with Ctrl+S (Cmd+S on a Mac). The
// server keeps the drafts. The box is cleared only once the server says it
// has the text, so a lost connection loses nothing. The hook keeps the
// class has-text on the box's parent while the box holds more than white
// space, and the style sheet uses it to show the button that stashes or
// the one that opens the list of drafts. A draft is taken back (the
// joseph:take-draft event, sent by the list) only into an empty box.
//
// Each message is sent with a key, in the form's [data-message-key] input,
// and the server takes a key once. The box is emptied when the server says
// it has the message. Until then a second press on send may be a repeat of
// a message that did arrive, so it goes with the same key as long as the
// text is the same and no new files are chosen. Session storage keeps the
// key with the draft, under its name with ":attempt" after it, for a page
// that is loaded again in between.
//
// A form with a [data-question] input sends the question that was asked
// when the text was begun, so that the words are not taken as the answer to
// one that came since. The server refuses them then (composer:refused), and
// the next send is for the question on the page.
const touch = window.matchMedia("(pointer: coarse)")

// This tab's name, kept for as long as the tab is open, to tell which tab
// wrote a draft's copy in local storage. A tab whose session storage
// refuses it has a name for as long as the page is open.
let pageTab
function tabId() {
  try {
    let id = sessionStorage.getItem("joseph:tab")
    if (!id) {
      id = Math.random().toString(36).slice(2)
      sessionStorage.setItem("joseph:tab", id)
    }
    return id
  } catch (_error) {
    pageTab = pageTab || Math.random().toString(36).slice(2)
    return pageTab
  }
}

// Where a draft's copy for other tabs is kept in local storage, as
// {tab, text}. Before 19 December 2026 the script kept the text alone,
// under the name itself, and a page loaded before then may still write it
// there; Composer.kept takes it when there is no copy of the new kind.
const sharedName = name => `${name}:shared`

function sharedDraft(stored) {
  if (stored === null) return null
  try {
    const draft = JSON.parse(stored)
    if (draft && typeof draft.tab === "string" && typeof draft.text === "string") return draft
  } catch (_error) {}
  return null
}

// Types a new line at the caret, as Shift+Enter would, so that it can be
// undone and the box hears an input event.
function newLine(box) {
  if (document.execCommand("insertText", false, "\n")) return
  box.setRangeText("\n", box.selectionStart, box.selectionEnd, "end")
  box.dispatchEvent(new Event("input", {bubbles: true}))
}

// 16 random bytes in hex: a message's key.
const newKey = () =>
  Array.from(crypto.getRandomValues(new Uint8Array(16)), byte => byte.toString(16).padStart(2, "0")).join("")

// Ctrl+S, or Cmd+S on a Mac, and nothing else held.
const isStashChord = event =>
  (event.ctrlKey || event.metaKey) && !event.shiftKey && !event.altKey && event.key.toLowerCase() === "s"

// With less than this many pixels of the page in view, as on a small phone
// with its keyboard open, a box with its buttons under the text stops
// growing at fewer lines, so that it covers no more of the conversation
// than six lines beside the buttons did.
const SHORT_VIEW = 480
const SHORT_LINES = 4

// How much of the page is in view, whatever the page is zoomed to.
const viewHeight = () => (window.visualViewport ? visualViewport.height * visualViewport.scale : innerHeight)

export const Composer = {
  mounted() {
    const form = this.el.form

    this.el.addEventListener("keydown", event => {
      if (this.stashes && isStashChord(event)) {
        // The browser would offer to save the page.
        event.preventDefault()
        this.stash()
        return
      }
      // Enter that ends an input method's composition is not a send.
      if (event.key !== "Enter" || event.isComposing || event.keyCode === 229) return
      // A modifier held for push-to-talk (assets/js/ptt.js) is not part of
      // the chord: Shift+Enter while dictating with Right Control held is a
      // new line, not Ctrl+Enter.
      const ptt = heldFlag()
      const has = flag => event[flag] && flag !== ptt
      const chord = has("ctrlKey") || has("metaKey")
      if (!chord && (event.shiftKey || has("altKey") || touch.matches)) {
        // The browser types no new line while Control, Alt or Command is
        // down, so it is typed here.
        if (ptt && event[ptt]) {
          event.preventDefault()
          newLine(this.el)
        }
        return
      }
      event.preventDefault()
      form.requestSubmit()
    })
    this.el.addEventListener("input", () => this.changed())

    // White space alone is not a message, unless files are attached to it
    // (the server marks the form then). This runs before LiveView hears
    // of the submit, so nothing is sent.
    this.submit = event => {
      const files = form.hasAttribute("data-has-attachments")
      const waiting = this.waiting()
      if (this.empty() && !files && !waiting) {
        event.preventDefault()
        event.stopImmediatePropagation()
        return
      }
      const text = this.el.value
      let attempt = this.attempt
      if (files || attempt?.text !== text || (attempt.emptied && !waiting)) {
        attempt = {text, key: newKey()}
        // While files wait for an earlier message the server holds any
        // other, so the earlier one's key is kept: with its own text back
        // in the box it can still go.
        if (!waiting || !this.attempt) this.setAttempt(attempt)
      }
      const input = form.querySelector("[data-message-key]")
      if (input) input.value = attempt.key
      const question = form.querySelector("[data-question]")
      if (question) question.value = this.question ?? this.asked()
    }
    form.addEventListener("submit", this.submit, true)

    // A press on the send button would take the focus from the box, and on
    // a phone that closes the keyboard between one message and the next.
    this.button = form.querySelector("[type=submit]")
    this.keepFocus = event => {
      if (document.activeElement === this.el) event.preventDefault()
    }
    if (this.button) this.button.addEventListener("mousedown", this.keepFocus)

    // The stash buttons are the server's to draw again, so the presses on
    // them are heard from the form.
    this.stashes = form.querySelector("[data-stash]") !== null
    if (this.stashes) {
      this.stashPress = event => {
        if (event.target.closest("[data-stash]")) this.keepFocus(event)
      }
      this.stashClick = event => {
        if (event.target.closest("[data-stash]")) this.stash()
      }
      form.addEventListener("mousedown", this.stashPress)
      form.addEventListener("click", this.stashClick)
      this.el.addEventListener("joseph:take-draft", event => this.take(event.detail.id))
      // After a change to the list of drafts, the server says where the
      // focus goes. If that has gone from the page, it goes to the box.
      this.handleEvent("composer:focus", ({to}) => {
        const target = (to && document.querySelector(to)) || this.el
        target.focus()
      })
    }

    // A press beside the buttons, in the row under the text, is a press on
    // the box.
    this.well = this.el.closest(".composer-box")
    if (this.well) {
      this.wellPress = event => {
        if (event.target === this.well) this.keepFocus(event)
      }
      this.wellClick = event => {
        if (event.target === this.well) this.el.focus()
      }
      this.well.addEventListener("mousedown", this.wellPress)
      this.well.addEventListener("click", this.wellClick)
    }

    // The width decides where the lines wrap, so the height follows it.
    this.resized = new ResizeObserver(() => {
      if (this.el.clientWidth !== this.width) this.grow()
    })
    this.resized.observe(this.el)

    // The keyboard leaves less room, and gives it back.
    this.short = viewHeight() < SHORT_VIEW
    this.viewed = () => {
      const short = viewHeight() < SHORT_VIEW
      if (short === this.short) return
      this.short = short
      this.grow()
    }
    window.visualViewport?.addEventListener("resize", this.viewed)

    this.handleEvent("composer:clear", () => {
      this.setAttempt(null)
      this.set("")
    })

    // The page has said why, and shows what a second send would answer.
    this.handleEvent("composer:refused", () => (this.question = this.asked()))

    // "Ask Joseph about this" on a widget (assets/js/widgets.js) puts a
    // line that names it here, after anything already typed. Nothing is
    // sent. Reply on an answer that may not have arrived puts its words
    // here only if the box is empty.
    this.el.addEventListener("joseph:insert", event => {
      if (event.detail.if_empty && !this.empty()) return
      this.set(withAsk(this.el.value, event.detail.text))
      this.el.focus()
      const end = this.el.value.length
      this.el.setSelectionRange(end, end)
      this.el.scrollTop = this.el.scrollHeight
    })

    this.attempt = this.keptAttempt()
    const kept = this.el.value === "" ? this.kept() : null
    // The text local storage need not hear of: this tab has not changed it.
    this.stored = kept ?? this.el.value
    if (kept) this.set(kept)
    else this.changed()
  },
  destroyed() {
    this.resized.disconnect()
    window.visualViewport?.removeEventListener("resize", this.viewed)
    if (this.well) {
      this.well.removeEventListener("mousedown", this.wellPress)
      this.well.removeEventListener("click", this.wellClick)
    }
    if (this.el.form) {
      this.el.form.removeEventListener("submit", this.submit, true)
      if (this.stashes) {
        this.el.form.removeEventListener("mousedown", this.stashPress)
        this.el.form.removeEventListener("click", this.stashClick)
      }
    }
    if (this.button) this.button.removeEventListener("mousedown", this.keepFocus)
  },
  // After a lost connection the page is drawn again, and the box still has
  // its text.
  reconnected() {
    this.changed()
    restoreReply(this)
  },
  // White space alone is an empty box.
  empty() {
    return this.el.value.trim() === ""
  },
  // The number of the question the page shows, "" with none, or undefined
  // for a box that answers none.
  asked() {
    return this.el.form.querySelector("[data-question]")?.dataset.question
  },
  // The text has changed, by typing or from here.
  changed() {
    this.question = this.empty() ? undefined : (this.question ?? this.asked())
    // The stash button comes and goes with the text, and takes its room.
    this.el.parentElement.classList.toggle("has-text", !this.empty())
    this.grow()
    // The user took the text away, so the same words typed again are a new
    // message, unless files still wait for the first one.
    if (this.attempt && this.attempt.text !== "" && this.el.value === "") {
      this.setAttempt(this.waiting() ? {...this.attempt, emptied: true} : null)
    }
    // The list of drafts is for an empty box. The style sheet has hidden
    // it already, and the server is told so that it stays closed.
    if (this.stashes && !this.empty() && document.getElementById("drafts-list")) {
      this.pushEvent("close_drafts", {}, () => {})
    }
    this.keep()
  },
  set(text) {
    this.el.value = text
    this.changed()
  },
  // Whether the box shows files of a message that got no answer.
  waiting() {
    return this.el.form.hasAttribute("data-unconfirmed")
  },
  // The last message sent that the server has not said it has: its text and
  // key, and whether the box has been emptied since.
  setAttempt(attempt) {
    this.attempt = attempt
    const name = this.el.dataset.keep
    if (!name) return
    try {
      if (attempt) sessionStorage.setItem(`${name}:attempt`, JSON.stringify(attempt))
      else sessionStorage.removeItem(`${name}:attempt`)
    } catch (_error) {}
  },
  keptAttempt() {
    const name = this.el.dataset.keep
    if (!name) return null
    try {
      const attempt = JSON.parse(sessionStorage.getItem(`${name}:attempt`))
      return typeof attempt?.text === "string" && typeof attempt?.key === "string" ? attempt : null
    } catch (_error) {
      return null
    }
  },
  // Storage may be full or switched off, and the box works without.
  kept() {
    const name = this.el.dataset.keep
    if (!name) return null
    try {
      const own = sessionStorage.getItem(name)
      if (own !== null) return own
    } catch (_error) {}
    try {
      const shared = sharedDraft(localStorage.getItem(sharedName(name)))
      if (shared) return shared.text
      // A draft an older script kept, which any tab may take over.
      const legacy = localStorage.getItem(name)
      if (legacy !== null) this.adopted = legacy
      return legacy
    } catch (_error) {
      return null
    }
  },
  keep() {
    const name = this.el.dataset.keep
    if (!name) return
    const text = this.el.value
    // An empty box is kept too, so that a reload does not take another
    // tab's text from local storage. A copy that cannot be written is
    // taken away, so that a reload takes the newer one in local storage
    // and not the one before.
    try {
      sessionStorage.setItem(name, text)
    } catch (_error) {
      try {
        sessionStorage.removeItem(name)
      } catch (_error) {}
    }
    if (text === this.stored) return
    this.stored = text
    try {
      const key = sharedName(name)
      const tab = tabId()
      if (text !== "") localStorage.setItem(key, JSON.stringify({tab, text}))
      else if (sharedDraft(localStorage.getItem(key))?.tab === tab) localStorage.removeItem(key)
      // An older script's draft that this tab started with is in this
      // tab's own copy now, or was sent.
      if (this.adopted !== undefined && localStorage.getItem(name) === this.adopted) localStorage.removeItem(name)
      this.adopted = undefined
    } catch (_error) {}
  },
  stash() {
    const text = this.el.value
    this.el.focus()
    if (this.empty()) return
    this.pushEvent("stash_draft", {body: text}, reply => {
      // More may have been typed since. Then the box keeps all of it, and
      // the draft holds what there was when it was stashed.
      if (reply.ok && this.el.value === text) this.set("")
    })
  },
  take(id) {
    // The server refuses when the box is not empty, and closes the list.
    this.pushEvent("take_draft", {id, empty: this.empty()}, reply => {
      if (typeof reply.body !== "string") return
      // Something was typed while the server answered. It stays in the
      // box, and the draft goes back in the list.
      if (!this.empty()) {
        this.pushEvent("stash_draft", {body: reply.body}, () => {})
        return
      }
      this.set(reply.body)
      this.el.focus()
      this.el.setSelectionRange(reply.body.length, reply.body.length)
      this.el.scrollTop = this.el.scrollHeight
    })
  },
  // On a narrow screen the text goes above the buttons once it is more
  // than one line beside them (.composer-box in app.css). The text alone
  // decides, measured beside the buttons each time, so the same words
  // always look the same.
  place() {
    const wrapper = this.el.parentElement
    wrapper.classList.remove("stacked")
    if (this.el.value === "" || !this.well || getComputedStyle(this.well).flexWrap !== "wrap") return
    const style = getComputedStyle(this.el)
    const padding = parseFloat(style.paddingTop) + parseFloat(style.paddingBottom)
    this.el.style.height = "0"
    const lines = (this.el.scrollHeight - padding) / parseFloat(style.lineHeight)
    wrapper.classList.toggle("stacked", lines > 1.5)
  },
  grow() {
    this.place()
    this.width = this.el.clientWidth
    const style = getComputedStyle(this.el)
    const most = parseInt(this.el.dataset.maxLines, 10) || 6
    const lines = this.short && this.el.parentElement.classList.contains("stacked") ? Math.min(most, SHORT_LINES) : most
    const padding = parseFloat(style.paddingTop) + parseFloat(style.paddingBottom)
    const limit = Math.ceil(parseFloat(style.lineHeight) * lines + padding)

    this.el.style.height = "auto"
    const wanted = this.el.scrollHeight
    this.el.style.height = `${Math.min(wanted, limit)}px`
    this.el.style.overflowY = wanted > limit ? "auto" : "hidden"
  },
}

// Shows a picture from the conversation full screen, in the same window.
//
// A picture in a message is a link to its file (a.file-image), and so is a
// link to a picture (a.file-view). A plain click or Enter on either opens
// the dialog here; a click with Ctrl, Cmd or Shift, or with the middle
// button, is left to the browser, which opens the file as it would any
// link. The pictures come and go with the messages, so the click is caught
// on the document.
//
// The dialog is a native modal one: the browser keeps the focus inside it
// and the page behind out of reach. Its parent has phx-update="ignore", so
// a change from the server leaves it open. It closes by its button, by
// Escape, by a click on the dark part and by the Android app's Back button
// (viewers.js), and the focus goes back to the link that opened it. Escape is taken before LiveView hears of it, so
// that it closes only the picture and not the tasks panel as well.
//
// The buttons at the sides and the left and right arrow keys step through
// the pictures and picture links of the same message, in the order they
// come in it. The message may change while the dialog is open, so they are
// looked up again at each step.
const PICTURE_LINKS = "a.file-image, a.file-view"

export const ImageViewer = {
  mounted() {
    const dialog = this.el.querySelector("dialog")
    const image = dialog.querySelector("img")
    const original = dialog.querySelector("a")
    const stage = dialog.querySelector("[data-image-viewer-stage]")
    const count = dialog.querySelector("[data-image-viewer-count]")
    const steps = [...dialog.querySelectorAll("[data-image-viewer-step]")]
    const closer = dialog.querySelector("[data-image-viewer-close]")
    this.dialog = dialog

    // The links of the message the picture on show belongs to. A link that
    // has left the page has no message, and stands alone.
    const links = () => {
      const link = this.current
      const message = link && link.isConnected && link.closest(".markdown")
      return message ? [...message.querySelectorAll(PICTURE_LINKS)] : [link]
    }

    const show = link => {
      const picture = link.querySelector("img")
      this.current = link
      image.alt = picture ? picture.alt : link.textContent.trim()
      image.src = link.href
      original.href = link.href

      const all = links()
      const at = all.indexOf(link)
      const focused = document.activeElement
      count.hidden = all.length < 2
      count.textContent = `${at + 1} / ${all.length}`
      steps.forEach(button => {
        button.hidden = all.length < 2
        button.disabled = !all[at + Number(button.dataset.imageViewerStep)]
      })
      // A button that has just gone out of use cannot keep the focus.
      if (steps.includes(focused) && (focused.disabled || focused.hidden)) {
        (steps.find(button => !button.disabled && !button.hidden) || closer).focus()
      }
    }

    const step = by => {
      const all = links()
      const next = all[all.indexOf(this.current) + by]
      if (next) show(next)
    }

    this.open = event => {
      if (event.defaultPrevented || event.button !== 0) return
      if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return
      const link = event.target.closest && event.target.closest(PICTURE_LINKS)
      // A browser without modal dialogs follows the link.
      if (!link || typeof dialog.showModal !== "function") return
      event.preventDefault()
      if (dialog.open) return

      this.opener = link
      show(link)
      dialog.showModal()
      viewers.opened(this.viewer)
    }
    document.addEventListener("click", this.open)

    // A tap does not always give a link the focus, so the browser's own
    // return of the focus is not relied on.
    const closed = () => {
      const opener = this.opener
      this.opener = null
      this.current = null
      viewers.closed(this.viewer)
      image.removeAttribute("src")
      if (opener && opener.isConnected) opener.focus({preventScroll: true})
    }
    const close = () => {
      dialog.close()
      closed()
    }
    this.viewer = {close}

    // The browser lets Tab leave a modal dialog for its own toolbar. Here it
    // goes round the dialog's controls.
    this.keys = event => {
      if (!dialog.open) return
      if (event.key === "Escape") {
        event.preventDefault()
        event.stopPropagation()
        close()
      } else if (event.key === "Tab") {
        const stops = [...dialog.querySelectorAll("a[href], button:not([disabled], [hidden])")]
        const edge = event.shiftKey ? stops[0] : stops[stops.length - 1]
        if (document.activeElement !== edge && dialog.contains(document.activeElement)) return
        event.preventDefault()
        stops[event.shiftKey ? stops.length - 1 : 0].focus()
      } else if (event.key === "ArrowLeft" || event.key === "ArrowRight") {
        if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return
        event.preventDefault()
        event.stopPropagation()
        step(event.key === "ArrowLeft" ? -1 : 1)
      }
    }
    window.addEventListener("keydown", this.keys, true)

    dialog.addEventListener("click", event => {
      const button = event.target.closest("button")
      if (button && button.dataset.imageViewerStep) step(Number(button.dataset.imageViewerStep))
      else if (button || event.target === dialog || event.target === stage) close()
    })

    // The browser closes the dialog itself at times, as a phone's back
    // gesture may, and says so a moment after. If another picture has been
    // opened by then, the news is no longer about the one on show.
    dialog.addEventListener("close", () => {
      if (!dialog.open) closed()
    })
  },
  destroyed() {
    document.removeEventListener("click", this.open)
    window.removeEventListener("keydown", this.keys, true)
    if (this.dialog.open) this.dialog.close()
    viewers.closed(this.viewer)
  },
}

// The search in the tasks panel's header. The magnifying glass opens the
// search box in the browser, so that the box takes the focus inside the
// tap: a phone shows its keyboard only then. Setting data-open is all it
// takes, and CSS grows the box out of the glass (and shrinks it back on
// closing), with the field visible from the start of the way in. The server is told,
// and draws the header the same way from then on. Closing, by the button or
// Escape, empties the box, tells the server (which shows the whole list
// again) and gives the focus back to the magnifying glass. Escape is taken
// here, so that it closes the search and not the tasks panel as well.
export const TaskSearch = {
  mounted() {
    const opener = () => this.el.querySelector("#tasks-search-open")
    const input = () => this.el.querySelector("#tasks-search-input")

    this.open = () => {
      this.el.dataset.open = "true"
      opener().setAttribute("aria-expanded", "true")
      input().focus()
      this.pushEvent("open_search", {})
    }

    this.close = () => {
      input().value = ""
      delete this.el.dataset.open
      opener().setAttribute("aria-expanded", "false")
      opener().focus()
      this.pushEvent("close_search", {})
    }

    this.clicks = event => {
      if (event.target.closest("#tasks-search-open")) this.open()
      else if (event.target.closest("#tasks-search-close")) this.close()
    }

    this.keys = event => {
      if (event.key !== "Escape" || !event.target.closest("#tasks-search")) return
      event.preventDefault()
      event.stopPropagation()
      this.close()
    }

    this.el.addEventListener("click", this.clicks)
    this.el.addEventListener("keydown", this.keys)
  },

  destroyed() {
    this.el.removeEventListener("click", this.clicks)
    this.el.removeEventListener("keydown", this.keys)
  }
}
