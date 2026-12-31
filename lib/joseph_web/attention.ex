defmodule JosephWeb.Attention do
  @moduledoc """
  What the user reads of a task that is marked as needing a look
  (`attention`): the same words on the task's page
  (`JosephWeb.SessionLive`) and in its row of the "Needs you" list
  (`JosephWeb.NeedsComponents`).
  """

  alias Joseph.Sessions
  alias Joseph.Sessions.Session

  @doc """
  What to read first, or `nil`: what a worker that stopped without a
  report wrote last, the error a turn ended in, or the end of the screen
  with the prompt the agent waits at.
  """
  def message(%Session{attention: "stopped_without_report", id: id}) do
    id
    |> Sessions.recent_events(20)
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{type: "stopped_without_report"} = event -> field(event, "last_message")
      _ -> nil
    end)
  end

  def message(%Session{attention: "turn_failed", id: id}) do
    last_event(id, "turn_failed", fn event ->
      [field(event, "error"), field(event, "message")]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")
    end)
  end

  def message(%Session{attention: "blocked", id: id}) do
    last_event(id, "blocked", fn event -> field(event, "screen") || field(event, "message") end)
  end

  def message(_session), do: nil

  defp last_event(id, type, fun) do
    id
    |> Sessions.recent_events(20)
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{type: ^type} = event -> fun.(event)
      _ -> nil
    end)
  end

  @doc "The kind of trouble, as a heading."
  def heading("stopped_without_report"), do: "Stopped without a report"
  def heading("stalled"), do: "Running, but gone quiet"
  def heading("turn_failed"), do: "Stopped on an error"
  def heading("blocked"), do: "Waiting at a prompt in its terminal"
  def heading("peer_no_reply"), do: "No reply from its peer"
  def heading(_attention), do: "Needs a look"

  @doc "What it means and what the user can do, or `nil`."
  def advice("stopped_without_report"),
    do:
      "The task's turn ended and it neither asked for input nor finished. " <>
        "Joseph has been told. The task does nothing until it gets a message."

  def advice("stalled"),
    do:
      "The task is in a turn, but its log and its terminal have shown nothing new " <>
        "for a long time. It may be stuck at a prompt. Look at the terminal."

  def advice("turn_failed"),
    do:
      "The task's turn ended in an error, so it reported nothing. Joseph has been told. " <>
        "The task does nothing until it gets a message, and a message makes it try again."

  def advice("blocked"),
    do:
      "The task's agent put up a prompt that only someone at its terminal can answer. " <>
        "Joseph has been told. Answer it in the terminal. This note stays until the turn " <>
        "ends, even after the prompt has been answered."

  def advice("peer_no_reply"),
    do:
      "The task sent another task a question and stopped to wait for the reply, which " <>
        "did not come in time. Joseph has been told. The task does nothing until it gets " <>
        "a message."

  def advice(_attention), do: nil

  defp field(%{payload: payload}, key), do: payload[key]
end
