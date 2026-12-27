defmodule JosephWeb.EditorProxy.Preferences do
  @moduledoc """
  The one address under the editor's path that this server answers
  itself: `/vscode/joseph-preferences`, where the editor's page fetches
  and saves the user's preferences (`Joseph.Editor.Preferences`). It is
  behind every rule of `JosephWeb.EditorProxy`, so only a script of this
  origin in a logged-in browser reaches it, and it is shut when the
  editor is.

    * `GET` answers `{"files": {name: {"text", "rev"}}}`.
    * `PUT` with `{"name", "text", "base"}` saves a file, or removes it
      when `text` is null, and answers `{"rev"}`. It is 409 when the file
      is not the version `base` names.
    * `POST` with `{"name", "text"}` keeps a browser's own copy aside.

  `page/1` is the other half: it puts the script that does this on the
  editor's page, ahead of the editor.
  """

  import Plug.Conn

  require Logger

  alias Joseph.Editor.Preferences

  @path "joseph-preferences"
  # The text can be twice as long and more once it is written as JSON.
  @max_body 4 * Preferences.max_bytes()
  # openvscode-server 1.109.5 starts the editor with this tag.
  @workbench ~r{<script type="module" src="([^"<>]*/out/vs/code/browser/workbench/workbench\.js)"></script>}

  @doc "Whether a path below the editor's is this one."
  def path?(rest), do: rest == [@path]

  @doc "Answers a request that has passed the proxy's rules."
  def call(conn) do
    cond do
      not Preferences.enabled?() -> answer(conn, 404, %{error: "not kept"})
      conn.method == "GET" -> index(conn)
      conn.method in ["PUT", "POST"] -> write(conn)
      true -> answer(conn, 405, %{error: "method"})
    end
  end

  defp index(conn) do
    case Preferences.all() do
      {:ok, files} -> answer(conn, 200, %{files: files})
      {:error, reason} -> failed(conn, reason)
    end
  end

  defp write(conn) do
    with {:ok, body, conn} <- read_body(conn, length: @max_body),
         :ok <- still_allowed(conn),
         {:ok, %{"name" => name, "text" => text} = params} <- Jason.decode(body) do
      result =
        if conn.method == "PUT",
          do: Preferences.put(name, text, params["base"]),
          else: Preferences.keep(name, text)

      case result do
        :ok ->
          answer(conn, 200, %{})

        {:ok, rev} ->
          answer(conn, 200, %{rev: rev})

        {:error, :conflict} ->
          answer(conn, 409, %{error: "conflict"})

        {:error, reason} when reason in [:invalid, :too_many] ->
          answer(conn, 422, %{error: reason})

        {:error, reason} ->
          failed(conn, reason)
      end
    else
      {:more, _part, conn} -> answer(conn, 413, %{error: "too large"})
      {:stopped, status} -> answer(conn, status, %{error: "stopped"})
      _ -> answer(conn, 400, %{error: "invalid"})
    end
  end

  # The body can take a while to come. As with what is passed to the
  # editor, the hold and the device are looked at again after it.
  defp still_allowed(conn) do
    cond do
      Joseph.Editor.Guard.held?() -> {:stopped, 503}
      not Joseph.Auth.active_device?(conn.assigns.current_device.id) -> {:stopped, 401}
      true -> :ok
    end
  end

  defp failed(conn, reason) do
    Logger.warning("Editor: the preferences cannot be kept (#{Joseph.Failure.name(reason)})")
    answer(conn, 500, %{error: "failed"})
  end

  defp answer(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("content-security-policy", "sandbox")
    |> put_resp_header("cross-origin-resource-policy", "same-origin")
    |> put_resp_header("cache-control", "private, no-store")
    |> send_resp(status, Jason.encode!(body))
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
