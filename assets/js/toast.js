// The root layout's #copy-toast, a line of text that shows for a few
// seconds. It is a status region, so a screen reader reads it out, and
// LiveView never redraws it.

const SHOW_MS = 4000

let timer = null

export function showToast(text, toast = document.getElementById("copy-toast")) {
  if (!toast) return
  clearTimeout(timer)
  toast.textContent = text
  toast.setAttribute("data-shown", "")
  timer = setTimeout(() => hideToast(toast), SHOW_MS)
}

export function hideToast(toast) {
  clearTimeout(timer)
  toast.removeAttribute("data-shown")
  toast.textContent = ""
}
