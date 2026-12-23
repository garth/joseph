// Attaching files to a message.
//
// The hook is on the form that holds the file input (attach_form/1 in
// JosephWeb.AttachmentComponents). That form is kept out of sight, apart
// from the message's own form, so that typing in the message box sends
// nothing to the server. Three things put files into the input:
//
//   * a press on a button that names the form in data-attach, which opens
//     the browser's own file chooser. On a phone that is where the photo
//     library, the camera and the files are offered;
//   * a paste into the message box named by data-box, when the clipboard
//     holds files, such as a screenshot or files copied in a file manager;
//   * a drop, which LiveView handles itself (phx-drop-target); drop_zone.js
//     decides when the drop zone's overlay shows;
//   * in the Android app, a share from another app (android.js).
//
// A paste of text is left alone. Text copied from a document or a
// spreadsheet often comes with a picture of itself as well, and that is
// still a paste of text.
//
// The server does the rest: it checks each file, takes it in pieces and
// draws the list of what is waiting to be sent.

import {attachMounted, attachDestroyed} from "./android"

// A screenshot on the clipboard is called image.png every time. It gets
// the time in its name, so that two of them can be told apart.
const GENERIC = /^image\.(png|jpe?g|gif|webp|bmp|tiff?)$/i

const pad = number => String(number).padStart(2, "0")

const stamp = () => {
  const now = new Date()
  const day = `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}`
  return `${day} ${pad(now.getHours())}.${pad(now.getMinutes())}.${pad(now.getSeconds())}`
}

const named = (file, index, files) => {
  if (file.name && !GENERIC.test(file.name)) return file
  const extension = (file.name || "image.png").split(".").pop().toLowerCase()
  const count = files.length > 1 ? ` ${index + 1}` : ""
  return new File([file], `Pasted image ${stamp()}${count}.${extension}`, {
    type: file.type,
    lastModified: file.lastModified,
  })
}

// Whether a paste is one of files. A clipboard with plain text and its
// formatted twin is text someone copied, whatever else comes with it.
export const pastedFiles = data => {
  if (!data || !data.files || data.files.length === 0) return []
  const types = Array.from(data.types || [])
  const formatted = types.includes("text/html") || types.includes("text/rtf")
  if (types.includes("text/plain") && formatted) return []
  return Array.from(data.files).map(named)
}

export const Attach = {
  mounted() {
    this.input = () => this.el.querySelector("input[type=file]")

    this.press = event => {
      const button = event.target.closest && event.target.closest("[data-attach]")
      if (!button || button.dataset.attach !== this.el.id) return
      event.preventDefault()
      const input = this.input()
      if (input) input.click()
    }
    document.addEventListener("click", this.press)

    this.paste = event => {
      const files = pastedFiles(event.clipboardData)
      if (files.length === 0) return
      event.preventDefault()
      this.upload(this.el.dataset.upload, files)
    }
    this.box = document.getElementById(this.el.dataset.box)
    if (this.box) this.box.addEventListener("paste", this.paste)

    attachMounted(this)
  },
  destroyed() {
    attachDestroyed(this)
    document.removeEventListener("click", this.press)
    if (this.box) this.box.removeEventListener("paste", this.paste)
  },
}
