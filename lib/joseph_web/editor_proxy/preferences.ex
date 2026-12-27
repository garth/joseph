defmodule JosephWeb.EditorProxy.Preferences do
  @moduledoc """
  The one address under the editor's path that this server answers
  itself: `/vscode/joseph-preferences`, where the editor's page exchanges
  the user's preferences with the server (`Joseph.Editor.Preferences`).

  It takes a `POST` of `{"files", "store", "saves"}` and gives the answer
  of `Joseph.Editor.Preferences.exchange/3`. There is nothing to `GET`, so
  every request has to name this origin in its `Origin` header, which is
  the proxy's rule for a write. A page the app serves from a project or a
  files area is sandboxed, so its origin is not this one. A script that
  does run in this origin has the editor's terminal, and with it more than
  this address could refuse it.

  It is behind every rule of `JosephWeb.EditorProxy`. The hold and the
  device are looked at again, as for what the proxy passes on
  (`JosephWeb.EditorProxy.Upstream.stop/1`), once the body has come, just
  before each change to the store and with each piece of the answer.

  `page/1` is the other half: it puts the script that does this on the
  editor's page, ahead of the editor.
  """

  import Plug.Conn

  require Logger

  alias Joseph.Editor.Preferences
  alias JosephWeb.EditorProxy.Upstream

  @path "joseph-preferences"
  # Text grows when it is written as JSON. The page leaves out what would
  # take a request past 9 MB (`MAX_JSON` in `editor_preferences.js`).
  @max_body 3 * Preferences.max_total()
  @piece 64_000
  # openvscode-server 1.109.5 starts the editor with this tag.
  @workbench ~r{<script type="module" src="([^"<>]*/out/vs/code/browser/workbench/workbench\.js)"></script>}

  @doc "Whether a path below the editor's is this one."
  def path?(rest), do: rest == [@path]

  @doc "Answers a request that has passed the proxy's rules."
  def call(conn) do
    cond do
      not Preferences.enabled?() -> refuse(conn, 404, "not kept")
      conn.method == "POST" -> exchange(conn)
      true -> refuse(conn, 405, "method")
    end
  end

  defp exchange(conn) do
    with {:ok, body, conn} <- read_body(conn, length: @max_body),
         {:ok, %{"files" => files} = params} <- Jason.decode(body),
         {:ok, answer} <- Preferences.exchange(files, params, fn -> allowed(conn) end) do
      log_refused(answer.refused)
      send_pieces(conn, Jason.encode!(answer))
    else
      {:more, _part, conn} ->
        refuse(conn, 413, "too large")

      {:stopped, reason} ->
        stopped(conn, reason)

      {:error, reason} when is_struct(reason) or reason == :invalid ->
        refuse(conn, 400, "invalid")

      {:error, reason} ->
        failed(conn, reason)

      {:ok, _other} ->
        refuse(conn, 400, "invalid")
    end
  end

  defp allowed(conn) do
    if reason = Upstream.stop(conn), do: {:stopped, reason}, else: :ok
  end

  defp stopped(conn, :held), do: refuse(conn, 503, "stopped")
  defp stopped(conn, :logged_out), do: refuse(conn, 401, "stopped")

  # Once the answer has begun, dropping the connection is the only way to
  # stop it, as with the editor's own.
  defp send_pieces(conn, body) do
    case allowed(conn) do
      :ok -> conn |> headers() |> send_chunked(200) |> send_piece(body)
      {:stopped, reason} -> stopped(conn, reason)
    end
  end

  defp send_piece(conn, ""), do: conn

  defp send_piece(conn, body) do
    size = min(byte_size(body), @piece)
    <<piece::binary-size(^size), rest::binary>> = body

    with :ok <- allowed(conn), {:ok, conn} <- chunk(conn, piece) do
      send_piece(conn, rest)
    else
      {:stopped, reason} ->
        raise JosephWeb.EditorProxy.Error, "the preferences stopped part way: #{inspect(reason)}"

      # The browser went away.
      {:error, _reason} ->
        conn
    end
  end

  # The browser has nobody to tell, so what stays as it is on both sides
  # is said here. A file's name is the user's own and is left out.
  defp log_refused(refused) do
    for reason <- refused |> Map.values() |> Enum.uniq() do
      Logger.warning("Editor: a preference was not saved (#{reason})")
    end
  end

  defp failed(conn, {:folder, why}) do
    Logger.warning("Editor: the preferences cannot be kept (#{why})")
    refuse(conn, 500, "failed")
  end

  defp failed(conn, reason) do
    Logger.warning("Editor: the preferences cannot be kept (#{Joseph.Failure.name(reason)})")
    refuse(conn, 500, "failed")
  end

  defp refuse(conn, status, error),
    do: conn |> headers() |> send_resp(status, Jason.encode!(%{error: error}))

  defp headers(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("content-security-policy", "sandbox")
    |> put_resp_header("cross-origin-resource-policy", "same-origin")
    |> put_resp_header("cache-control", "private, no-store")
    # So that an answer cut off at a logout stops at the browser too.
    |> put_resp_header("x-accel-buffering", "no")
  end

  @doc """
  The editor's page with the script in place of the tag that starts the
  editor. The script fetches the preferences and then starts the editor
  itself, because the editor reads them as it starts. A page without that
  one tag is passed on as it is, and the editor then keeps its
  preferences in the browser.
  """
  def page(html) do
    case Regex.scan(@workbench, html) do
      [[tag, workbench]] ->
        script = JosephWeb.Endpoint.static_path("/assets/js/editor_page.js")

        String.replace(
          html,
          tag,
          ~s(<script type="module" src="#{script}" data-workbench="#{workbench}"></script>)
        )

      _ ->
        Logger.warning("Editor: its page is not as expected, so preferences stay in each browser")
        html
    end
  end
end
