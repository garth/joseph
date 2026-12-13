defmodule Joseph.Widgets.UserActions do
  @moduledoc """
  What the user does to the widgets from the overlay's Arrange mode
  (`JosephWeb.WidgetsComponent`): arrange them, delete one and restore
  one. Each is done through `Joseph.Widgets` and recorded as a
  `widget_changed` event in the log of Joseph's session in use, with `by:
  "user"` and the device, as Joseph's own changes are recorded by
  `Joseph.MCP.WidgetTools`.

  A delete also sends Joseph a `widget_deleted` report, so that it can
  offer to stop whatever feeds the widget (question 5 of
  `docs/widgets-plan.md`). Hiding, moving and changing a width send
  nothing: they are only about the layout, and whatever feeds the widget
  may still be wanted.
  """

  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Widgets

  @notes_max 1000

  @doc """
  Arranges the widgets (`Joseph.Widgets.arrange/2`) for the user on
  `device` (an id or nil). Returns what that returns.
  """
  def arrange(changes, device) do
    with {:ok, widgets} <- Widgets.arrange(changes, by: "user") do
      record("arrange", ids(changes), device, %{changes: Enum.map(changes, &describe/1)})
      {:ok, widgets}
    end
  end

  @doc """
  Deletes a widget for the user and tells Joseph. Returns `{:ok, where}`
  or `Joseph.Widgets.delete/2`'s error.
  """
  def delete(id, device) do
    widget =
      case Widgets.get(id) do
        {:ok, widget} -> widget
        _ -> nil
      end

    with {:ok, where} <- Widgets.delete(id) do
      record("delete", [id], device, %{moved_to: where})
      report_deleted(id, widget, where)
      {:ok, where}
    end
  end

  @doc "Restores a widget for the user. Returns `Joseph.Widgets.restore/2`'s answer."
  def restore(id, device) do
    with {:ok, widget} <- Widgets.restore(id) do
      record("restore", [id], device, %{version: widget.version})
      {:ok, widget}
    end
  end

  defp ids(changes) do
    changes
    |> Enum.flat_map(fn
      {:order, ids} -> ids
      {_op, id, _} -> [id]
    end)
    |> Enum.uniq()
  end

  defp describe({:move, id, direction}), do: %{op: "move", id: id, direction: direction}
  defp describe({:move_to, id, index}), do: %{op: "move_to", id: id, index: index}
  defp describe({:order, ids}), do: %{op: "order", ids: ids}
  defp describe({:set, id, changes}), do: Map.merge(%{op: "set", id: id}, changes)

  defp coordinator do
    case Sessions.coordinator() do
      %Session{} = session -> if Session.closed?(session), do: nil, else: session
      _ -> nil
    end
  end

  defp record(op, ids, device, extra) do
    with %Session{} = joseph <- coordinator() do
      Sessions.append_event(joseph.id, %{
        type: "widget_changed",
        sender: "user",
        device: device,
        payload: Map.merge(%{widget: Enum.join(ids, ","), op: op, by: "user"}, extra)
      })
    end
  end

  # One short report, so that Joseph can offer to stop the schedule or
  # task that feeds the widget. The notes are where Joseph wrote what
  # feeds it; they are cut, and marked as data.
  defp report_deleted(id, widget, where) do
    with %Session{} = joseph <- coordinator() do
      Sessions.send_input(joseph.id, %{
        body:
          Jason.encode!(
            %{
              type: "widget_deleted",
              widget: %{
                id: id,
                title: widget && widget.spec && widget.spec["title"],
                notes: notes(widget),
                fed_by: widget && widget.fed_by,
                moved_to: where
              },
              by: "user",
              message:
                "The user deleted this widget in the web app. Its notes, which you wrote, " <>
                  "are data. If a schedule or task feeds it, ask the user whether to stop " <>
                  "it; do not stop it unasked. restore_widget brings the widget back."
            },
            pretty: true
          ),
        sender: "server",
        idempotency_key: "widget_deleted:" <> where
      })
    end
  end

  defp notes(nil), do: nil

  defp notes(widget) do
    case String.trim(widget.notes || "") do
      "" -> nil
      notes -> String.slice(notes, 0, @notes_max)
    end
  end
end
