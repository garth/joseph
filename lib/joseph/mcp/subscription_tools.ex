defmodule Joseph.MCP.SubscriptionTools do
  @moduledoc """
  Joseph's one tool for subscriptions, `list_subscriptions`, which only
  reads: the subscriptions are files in the vault that Joseph cannot
  change. `Joseph.MCP.Tools` lists it with the others and passes its
  calls here.
  """

  alias Joseph.Secrets
  alias Joseph.Subscriptions

  @definitions [
    %{
      name: "list_subscriptions",
      roles: [:coordinator],
      description:
        "List the subscriptions: the MQTT topics the server listens to and what a message " <>
          "on them does, which is to notify the user's devices or to start a task. Each has " <>
          "its state: ok, paused, topic_not_allowed (the server's configuration does not " <>
          "allow one of its topics), broker_away (the server is not connected to the " <>
          "broker, so no message arrives), limited (it has started as many tasks as it may " <>
          "in an hour, and messages are dropped), failed (its last start failed, and last " <>
          "says why) or task_failed (the task it last started failed). One that starts " <>
          "tasks has its report setting, which is read as a schedule's is, and last: what " <>
          "its newest messages did, with the task. broker is connected, away or none. " <>
          "problems names the files that could not be used. You cannot change a " <>
          "subscription: it is a file in the vault's subscriptions folder, which the user " <>
          "or a task edits.",
      inputSchema: %{type: "object", properties: %{}}
    }
  ]

  @doc "The tools' definitions, in the shape `Joseph.MCP.Tools` keeps its own."
  def definitions, do: @definitions

  @doc "The names of the tools this module runs."
  def names, do: Enum.map(@definitions, & &1.name)

  @doc "Runs the tool. Returns `{:ok, result}`."
  def run(_caller, "list_subscriptions", _args) do
    {:ok,
     Secrets.masked_strings(%{
       broker: Subscriptions.broker(),
       subscriptions: Enum.map(Subscriptions.overview(), &compact/1),
       problems: Subscriptions.problems()
     })}
  end

  # The fields that are null say nothing.
  defp compact(%{} = map) do
    for {key, value} <- map, value != nil, into: %{}, do: {key, compact(value)}
  end

  defp compact(value), do: value
end
