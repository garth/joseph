defmodule JosephWeb.PermissionRecordLive do
  @moduledoc """
  A page with one permission request as the task's log draws it
  (`JosephWeb.PermissionComponents.record/1`). The log is a stream, and
  LiveView's test client does not draw a component inside a stream again
  after an event, as a browser does.
  """
  use Phoenix.LiveView

  @impl true
  def mount(_params, %{"request" => request}, socket),
    do: {:ok, assign(socket, :request, request)}

  @impl true
  def render(assigns) do
    ~H"""
    <JosephWeb.PermissionComponents.record id="log" request={@request} />
    """
  end
end
