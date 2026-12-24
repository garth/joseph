defmodule JosephWeb.LoginHTML do
  @moduledoc "The pages for logging in."

  use JosephWeb, :html

  embed_templates "login_html/*"

  @doc """
  The dialog that scans the QR code from `joseph login` with the device's
  camera. `assets/js/login_scan.js` opens it and says in `#scan-status` how
  it is going. Its form posts to the same address as a typed code, and has
  a field of its own so that a scanned login never shows in the page or in
  the browser's list of what was typed. The decoder's script is fetched
  from `data-decoder`, only when the browser needs it.
  """
  def scan_dialog(assigns) do
    ~H"""
    <%!-- As with the confirmation dialog, no class here may set display. --%>
    <dialog
      id="scan-dialog"
      aria-modal="true"
      aria-labelledby="scan-title"
      aria-describedby="scan-help"
      data-decoder={~p"/assets/js/qr_decoder.js"}
      data-state="starting"
      class="scan-dialog glass glass-sheet"
    >
      <div class="scan-dialog-grip" aria-hidden="true"></div>
      <h2 id="scan-title" class="text-base font-semibold leading-6 tracking-tight">
        Scan the QR code
      </h2>
      <p id="scan-help" class="mt-1 text-sm leading-5 text-ink-muted">
        Point the camera at the QR code that joseph login shows. It is read on this device.
      </p>
      <div class="scan-view" aria-hidden="true">
        <video id="scan-video" playsinline muted disablepictureinpicture tabindex="-1"></video>
        <span class="scan-frame"></span>
        <.icon name="hero-video-camera-slash" class="scan-off size-10" />
      </div>
      <p id="scan-status" role="status" class="scan-status text-sm leading-5"></p>
      <div class="scan-actions">
        <.action id="scan-cancel" type="button">Cancel</.action>
        <.action id="scan-retry" type="button" variant="primary" hidden>Try again</.action>
      </div>
      <.form for={%{}} as={:login} action={~p"/login/code"} id="scan-form" hidden>
        <input id="scan-code" name="login[code]" type="hidden" autocomplete="off" />
      </.form>
    </dialog>
    """
  end
end
