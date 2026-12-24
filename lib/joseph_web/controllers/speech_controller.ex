defmodule JosephWeb.SpeechController do
  @moduledoc """
  Speech for a page that reads a reply aloud (`assets/js/server_voice.js`).

  `POST /speech` with `{"text": "..."}` answers a WAV file of those words in
  Joseph's voice (`Joseph.Speech`). It takes words and nothing else, no
  message's number and no path, so nobody can hear through it what they
  could not already read. It needs a logged-in device and the page's
  forgery token, and the browser is told to store nothing.

  Otherwise it answers JSON with an `error`: 400 for no words, 413 for more
  than `Joseph.Speech.max_chars/0` or for words that take too long to say,
  429 over the limits (`Joseph.Speech.Limiter`) or while the service is
  taken up with others, 503 when the server has no voice or the
  service did not answer. The route's requests are left out of the log.
  """

  use JosephWeb, :controller

  alias Joseph.Speech

  def create(conn, params) do
    conn =
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")

    case speak(params, conn.assigns.current_device.id) do
      {:ok, wav} ->
        conn |> put_resp_content_type("audio/wav", nil) |> send_resp(200, wav)

      {:error, reason} ->
        conn |> put_status(status(reason)) |> json(%{error: reason})
    end
  end

  defp speak(%{"text" => text}, device) when is_binary(text), do: Speech.speak(text, device)
  defp speak(_params, _device), do: {:error, :empty}

  defp status(:empty), do: 400
  defp status(:too_long), do: 413
  defp status(:busy), do: 429
  defp status(reason) when reason in [:off, :failed], do: 503
end
