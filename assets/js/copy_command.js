// Buttons that copy a command for the user to paste somewhere else, such
// as the workspaces overlay's "Open in terminal" button
// (JosephComponents.terminal_button/1):
//
//   data-copy-command   the text to copy
//   data-copied         what the toast says once it is copied
//
// A click anywhere on the page is looked at here, so a button LiveView
// draws later, or one in an overlay's portal, needs nothing of its own.
// The toast is the root layout's #copy-toast, a status region that
// LiveView never redraws: it shows for a few seconds and is read out by
// screen readers. The focus stays on the button.

const SHOW_MS = 4000

// What the toast says for `el` after a copy that worked (`ok`) or not.
export function copyMessage(el, ok) {
  if (!ok) return "The browser did not allow the copy."
  const said = el.getAttribute("data-copied")
  return said && said.trim() ? said.trim() : "Copied."
}

// Puts `text` on the clipboard, by the Clipboard API where the browser
// allows it and by a hidden text area otherwise, as an older Safari or a
// page over plain HTTP needs. Answers whether it worked.
export async function writeClipboard(text, {nav = navigator, doc = document} = {}) {
  if (nav.clipboard && nav.clipboard.writeText) {
    try {
      await nav.clipboard.writeText(text)
      return true
    } catch (_error) {
      // Fall through to the older way.
    }
  }
  const focused = doc.activeElement
  const area = doc.createElement("textarea")
  area.value = text
  area.setAttribute("readonly", "")
  area.style.cssText = "position:fixed;left:-9999px;top:0;opacity:0"
  doc.body.appendChild(area)
  area.select()
  let done = false
  try {
    done = doc.execCommand("copy")
  } catch (_error) {
    done = false
  }
  area.remove()
  if (focused && focused.focus) focused.focus()
  return done
}

// Wires up `toast`, the root layout's #copy-toast. Answers a function
// that undoes it, for the tests.
export function installCopyCommand(toast, {doc = document, write = writeClipboard} = {}) {
  let timer = null

  const say = text => {
    clearTimeout(timer)
    toast.textContent = text
    toast.setAttribute("data-shown", "")
    timer = setTimeout(() => {
      toast.removeAttribute("data-shown")
      toast.textContent = ""
    }, SHOW_MS)
  }

  const onClick = async event => {
    const button = event.target.closest && event.target.closest("[data-copy-command]")
    if (!button) return
    event.preventDefault()
    const ok = await write(button.getAttribute("data-copy-command"))
    say(copyMessage(button, ok))
  }

  doc.addEventListener("click", onClick)
  return () => {
    clearTimeout(timer)
    doc.removeEventListener("click", onClick)
  }
}
