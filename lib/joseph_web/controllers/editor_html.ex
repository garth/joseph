defmodule JosephWeb.EditorHTML do
  @moduledoc """
  The page a browser gets when the editor (`Joseph.Editor`) will not open
  what it asked for, from `JosephWeb.EditorController` and
  `JosephWeb.EditorProxy`.
  """

  use JosephWeb, :html

  embed_templates "editor_html/*"

  @doc "Sends the refusal page for `reason` with `status`."
  def refused(conn, status, reason) do
    conn
    |> Plug.Conn.put_status(status)
    |> Phoenix.Controller.put_secure_browser_headers(%{"permissions-policy" => "camera=()"})
    |> Phoenix.Controller.put_format("html")
    |> Phoenix.Controller.put_root_layout(html: {JosephWeb.Layouts, :root})
    |> Phoenix.Controller.put_layout(false)
    |> Phoenix.Controller.put_view(html: __MODULE__)
    |> Phoenix.Controller.render(:refused,
      title: title(reason),
      message: message(reason),
      page_title: "Editor"
    )
  end

  @doc "The page's heading for a reason."
  def title(:restarting), do: "The editor is restarting"
  def title(:not_answering), do: "The editor is not answering"
  def title(_reason), do: "The editor did not open"

  @doc "What the page says for a reason of `Joseph.Editor` or the proxy."
  def message(:disabled), do: "The editor is not set up on this server."
  def message(:not_found), do: "There is no such workspace."
  def message(:removed), do: "That workspace's folder has been removed."

  def message(reason) when reason in [:no_folder, :other_window],
    do: "The editor opens one workspace at a time. Choose one from the workspaces list in Joseph."

  def message(:other_parameter),
    do:
      "The editor opens a workspace by its folder alone, and that address asked for more. " <>
        "Choose the workspace from the workspaces list in Joseph."

  def message(:elsewhere),
    do:
      "The editor opens only from Joseph itself, not from a link on another site. " <>
        "Choose the workspace from the workspaces list in Joseph."

  def message(reason) when reason in [:unknown, :outside],
    do:
      "That folder is not one of Joseph's workspaces, or inside one, so the editor will not open it."

  def message(:not_a_directory),
    do: "That folder is not there, or part of its path is a link, so the editor will not open it."

  def message(:restarting),
    do:
      "The editor is restarting because a device was logged out. " <>
        "This page tries again by itself in a few seconds."

  def message(:not_answering),
    do: "The editor is not answering. It may be starting: try again shortly."

  def message(_reason), do: "That address does not name a folder the editor can open."
end
