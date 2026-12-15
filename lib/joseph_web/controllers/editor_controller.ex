defmodule JosephWeb.EditorController do
  @moduledoc """
  The links that open a workspace in the editor (`Joseph.Editor`):
  `/code/<workspace id>` and `/code/repo/<name>`. A link names a
  workspace the server knows, never a path. The folder is looked up and
  checked here, and the browser is sent to the editor's own address,
  `/vscode/?folder=<path>`, where `JosephWeb.EditorProxy` checks it again.
  """

  use JosephWeb, :controller

  require Logger

  alias Joseph.Editor

  def workspace(conn, %{"id" => id}), do: open(conn, {:workspace, id})
  def repo(conn, %{"name" => name}), do: open(conn, {:repo, name})

  defp open(conn, target) do
    with true <- Editor.enabled?() || {:error, :disabled},
         {:ok, folder} <- Editor.resolve(target) do
      redirect(conn, to: Editor.address(folder))
    else
      {:error, reason} ->
        Logger.warning(
          "Editor: refused a link (#{reason}) for device #{conn.assigns.current_device.id}"
        )

        JosephWeb.EditorHTML.refused(conn, 404, reason)
    end
  end
end
