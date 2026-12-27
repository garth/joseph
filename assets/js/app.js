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
import {hooks as colocatedHooks} from "phoenix-colocated/joseph"
import topbar from "../vendor/topbar"
import {AppMenu} from "./app_menu"
import {MarkdownViewer} from "./markdown_viewer"
import {PermissionCard} from "./permission_card"
import {ScrollBottom, ScrollTarget, Composer, ImageViewer, LocalTime, Elapsed, NoteAge, Visibility, TaskSearch, timeZone} from "./hooks"
import {TerminalHook} from "./terminal"
import {scheduleLink} from "./schedule_link"
import {Activity} from "./activity"
import {Attach} from "./attachments"
import {Notifications, PushClaim, registerServiceWorker} from "./notifications"
import {Phone} from "./phone"
import {clearShown} from "./notification_clear"
import {watchViewport} from "./viewport"
import {GlassRefract} from "./glass"
import {Underlay} from "./underlay"
import {Dictation} from "./dictation"
import {PushToTalkSetting} from "./ptt"
import {ReadAloud, ReadAloudSetting} from "./read_aloud"
import {AssistantSetting, assistBusy} from "./assist"
import {UsagePanel} from "./usage_panel"
import {TopicPicker} from "./topic_picker"
import {WidgetsArrange, WidgetsPanel, WidgetTime} from "./widgets"
import {OverlayBack, OverlayPanel} from "./overlay"
import {WidgetTabs} from "./widget_tabs"
import {inApp, onApp, watchAndroid} from "./android"
import {ignoreStirs} from "./stir"
import {pageAwake, KeepScreenOnSetting} from "./wake_lock"
import {installDropZone} from "./drop_zone"
import {cardFocusTarget} from "./card_focus"
import {needsFocusTarget} from "./needs_focus"
import {TaskMotion} from "./task_motion"
import {ReplyLine, followReply} from "./reply"
import {checkOrigin} from "./origin_check"
import {installConfirmDialog} from "./confirm_dialog"
import {onReload, takeReloaded} from "./stale_page"
import {installCopyCommand} from "./copy_command"
import {installLoginScan} from "./login_scan"

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
// An old link to one schedule (/schedules#schedule-<id>) opens it in the
// schedules overlay. The address has to say so before the LiveSocket is
// made, because it reads the address then.
const scheduleAddress = scheduleLink(window.location.href)
if (scheduleAddress) window.history.replaceState(window.history.state, "", scheduleAddress)
// A page JosephWeb.StalePage reloaded after an update says so in its
// address. The mark goes back to the server as a connect param, so that the
// page is not reloaded again if it still has the old files.
const {reloaded, address: unmarked} = takeReloaded(window.location.href)
if (unmarked) window.history.replaceState(window.history.state, "", unmarked)
// The server says when this page's files are out of date. The assistant
// gesture often wakes a page that then reconnects and hears this, so the
// reload waits until its words are sent or kept.
window.addEventListener("phx:joseph:reload", onReload(reloaded, assistBusy))

const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  // A function, so that the time zone is read again at each connection.
  params: () => ({_csrf_token: csrfToken, time_zone: timeZone(), reloaded}),
  hooks: {...colocatedHooks, AppMenu, ScrollBottom, ScrollTarget, Composer, ImageViewer, MarkdownViewer, PermissionCard, LocalTime, Elapsed, NoteAge, Visibility, Notifications, PushClaim, Phone, Activity, TaskSearch, Attach, GlassRefract, Underlay, Dictation, PushToTalkSetting, KeepScreenOnSetting, ReadAloud, ReadAloudSetting, AssistantSetting, UsagePanel, TopicPicker, WidgetsArrange, WidgetsPanel, OverlayPanel, OverlayBack, WidgetTabs, WidgetTime, TaskMotion, ReplyLine, Terminal: TerminalHook},
})

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#8a78ec"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// A button with data-confirm asks in the app's own dialog, never in the
// browser's confirm() box (confirm_dialog.js).
const confirmDialog = document.getElementById("confirm-dialog")
if (confirmDialog) installConfirmDialog(confirmDialog)

// Buttons that copy a command, such as a workspace's "Open in terminal",
// and the toast that says so (copy_command.js).
const copyToast = document.getElementById("copy-toast")
if (copyToast) installCopyCommand(copyToast)

// The login page's "Scan QR code", where there is a camera (login_scan.js).
const scanDialog = document.getElementById("scan-dialog")
if (scanDialog) installLoginScan(scanDialog)

// The quote at the top of a reply goes to the message it answers.
document.addEventListener("click", followReply)

// A page of tasks that was turned to starts at its top.
window.addEventListener("phx:tasks:page", () => {
  document.getElementById("tasks-scroll")?.scrollTo({top: 0})
})

// A task's card was clicked to filter the conversation. Where the tasks
// are in a sliding panel, the panel closes and the focus goes to the
// conversation it filters. Where they are beside it, nothing moves. A row
// of the "Needs you" list does the same and names what takes the focus
// (`detail.to`): the message box for a reply, or the row's message.
window.addEventListener("joseph:task-filtered", event => {
  const panel = document.getElementById("tasks-panel")
  const close = document.getElementById("tasks-close")
  if (!panel || !close || !panel.hasAttribute("data-open")) return
  liveSocket.execJS(close, close.getAttribute("phx-click"))
  // Closing gives the focus back to the button that opened the panel, two
  // animation frames later; the conversation takes it after that.
  const frame = f => window.requestAnimationFrame(f)
  const target = () =>
    document.getElementById(event.detail?.to) || document.getElementById("messages")
  frame(() => frame(() => frame(() => target()?.focus())))
})

// A task's card was archived or unarchived from its own button. Its
// neighbours are noted at the click, since the card may leave the list.
// Once the page shows the change, the focus moves as `cardFocusTarget`
// says.
let cardAction = null
window.addEventListener("joseph:card-action", (event) => {
  const card = event.target.closest("[data-task-card]")
  if (!card) return
  const sibling = (el, step) => {
    let next = el[step]
    while (next && !next.hasAttribute("data-task-card")) next = next[step]
    return next?.id
  }
  cardAction = {
    id: card.id,
    next: sibling(card, "nextElementSibling"),
    previous: sibling(card, "previousElementSibling"),
  }
})
window.addEventListener("phx:tasks:acted", ({detail}) => {
  const noted = cardAction?.id === detail.card ? cardAction : {id: detail.card}
  cardAction = null
  const byId = (id) => document.getElementById(id)
  // The search box and the heading it covers are hidden with visibility,
  // which keeps their boxes, so a box alone does not make one shown.
  const shown = (el) => el.getClientRects().length > 0 && getComputedStyle(el).visibility === "visible"
  window.requestAnimationFrame(() => {
    cardFocusTarget(detail, noted, byId, shown)?.focus()
  })
})

// A button of a row in the "Needs you" list was pressed and is gone: the
// row takes the focus the button lost (`needsFocusTarget`).
window.addEventListener("phx:needs:focus", ({detail}) => {
  window.requestAnimationFrame(() => {
    const byId = (id) => document.getElementById(id)
    needsFocusTarget(detail.id, detail.part, document.activeElement, document.body, byId)?.focus()
  })
})

// Keep every page above the on-screen keyboard.
watchViewport(window, {keep: element => liveSocket.js().ignoreAttributes(element, ["style"])})
watchAndroid()
// Say so when the server will refuse this page's sockets.
checkOrigin({app: inApp()})
// Keeps the screen on, where this device has that switched on.
pageAwake()
ignoreStirs(onApp)
installDropZone()

// The service worker shows notifications and makes Joseph installable.
window.addEventListener("load", () => registerServiceWorker())

// A page that shows what a notification on this device was about clears
// it: when the page loads or is navigated to, and when it comes back on
// screen.
window.addEventListener("load", () => clearShown())
window.addEventListener("phx:page-loading-stop", () => clearShown())
document.addEventListener("visibilitychange", () => clearShown())

// connect if there are any LiveViews on the page
liveSocket.connect()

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

