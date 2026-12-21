defmodule Joseph.Repo.Migrations.AppNoticesPermissionBodies do
  use Ecto.Migration

  # Before this version the body of a permission request's notification
  # could hold a field's name or the tool's name as an MCP server or
  # Copilot wrote it, and either can hold a secret. The Android apps'
  # outbox keeps a notification's words until the app acknowledges them
  # and sends them again on the next connection, so a phone that was away
  # would still be shown the old words. This gives every such notification
  # that the app has not acknowledged (not the "catch-up" one, which only
  # counts requests) the words a new one has for a tool
  # the server does not know (`JosephWeb.PermissionView.notice/2`). The
  # title, the task's name, is left as it is.
  @body "It wants to use a tool."

  def up, do: execute(rewrite())

  def down, do: :ok

  @doc false
  def rewrite do
    """
    UPDATE app_notices
    SET payload = json_set(payload, '$.body', '#{@body}')
    WHERE kind = 'notify' AND category = 'permission' AND tag LIKE 'permission-%'
      AND payload IS NOT NULL
      AND json_valid(payload) AND json_type(payload, '$.body') IS NOT NULL
    """
  end
end
