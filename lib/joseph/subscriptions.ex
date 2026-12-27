defmodule Joseph.Subscriptions do
  @moduledoc """
  Subscriptions: MQTT topic filters the server listens to, each with
  what to do when a message arrives. The design is in
  `docs/subscriptions-plan.md`; notifying the user and starting a task
  are built (`Joseph.Subscriptions.Subscription`).

  A subscription is a file in the vault's `subscriptions/` folder, read
  by a `Joseph.Schedules.Store` of its own (`Joseph.Subscriptions.Store`).
  The server connects to one broker (`Joseph.Subscriptions.Connection`)
  and hands each message to `Joseph.Subscriptions.Dispatcher`, which
  gives those that start a task to `Joseph.Subscriptions.Starter`.

  Configuration, under `config :joseph, :subscriptions`:

    * `:topics`, the filters a subscription may use, every topic it
      listens to being within one of them. With none, no subscription
      is used.
    * `:mqtt`, the broker: `:url` (`mqtt://host:port`), `:username`,
      `:password_file`, `:client_id` (default `joseph`), and
      `:keep_alive` in seconds (default 60). With no `:url` the server
      does not connect.
    * `:max_rate`, the most notifications one subscription may send in
      an hour, and the most tasks it may start, whatever its file's
      `rate` says (default 12);
    * `:total_rate`, the most all subscriptions together may send in an
      hour (default 30);
    * `:poll_interval`, how often the folder is read (default 5 s,
      `nil` in tests).
  """

  alias Joseph.Subscriptions.{Connection, Start, Topic}

  @doc "The PubSub topic the subscriptions' store broadcasts on."
  def topic, do: "subscriptions"

  @doc "The topic filters a subscription may use."
  def allowed, do: config() |> Keyword.get(:topics, []) |> List.wrap()

  @doc "The most notifications one subscription may send in an hour."
  def max_rate, do: positive(:max_rate, 12)

  @doc "The most notifications all subscriptions together may send in an hour."
  def total_rate, do: positive(:total_rate, 30)

  defp positive(key, default) do
    case Keyword.get(config(), key) do
      value when is_integer(value) and value > 0 -> value
      _ -> default
    end
  end

  @doc "The broker's settings, or `nil` when there is no broker to connect to."
  def mqtt do
    case Keyword.get(config(), :mqtt, []) do
      mqtt when is_list(mqtt) -> if mqtt[:url] in [nil, ""], do: nil, else: mqtt
      _ -> nil
    end
  end

  @doc "The subscriptions, ordered by ID, paused ones too."
  def list, do: Joseph.Schedules.Store.list(Joseph.Subscriptions.Store)

  @doc "The files that are not subscriptions as they stand: a map of file name to problems."
  def problems, do: Joseph.Schedules.Store.problems(Joseph.Subscriptions.Store)

  @doc """
  The subscription `id` as its file stands now, if it is in use: not
  paused, and with every filter within the configuration's `:topics`.
  Otherwise `nil`.
  """
  def in_use(id) do
    with %{paused: false} = sub <- Joseph.Schedules.Store.get(Joseph.Subscriptions.Store, id),
         true <- Enum.all?(sub.topics, &Topic.within?(&1, allowed())) do
      sub
    else
      _ -> nil
    end
  end

  # A start is written as `starting` before the task is asked for and
  # finished at once, so one that stays so was stopped in the middle.
  @starting_for 60

  @doc """
  Every subscription with how it stands, for `list_subscriptions`. A
  subscription's `state` is `paused`, `topic_not_allowed` (a filter is
  outside the configuration's `:topics`), `broker_away`, `limited` (its
  last messages were dropped for the hour's `rate`, which is still
  used up at `now`), `failed` (its last start failed, or was begun over
  a minute before `now` and never finished), `task_failed`
  (the task it last started failed) or `ok`, with `broker` as `broker/0`
  gives it. `last` is its newest
  `Joseph.Subscriptions.Start`, with the task, for one that starts
  tasks.
  """
  def overview(now \\ DateTime.utc_now(), broker \\ broker()) do
    connected? = broker == "connected"

    for sub <- list() do
      last = if sub.action == "new-session", do: Start.last(sub.id)
      task = last && last.session_id && Joseph.Sessions.get_session(last.session_id)
      rate = min(sub.rate, max_rate())

      state =
        cond do
          sub.paused -> "paused"
          not Enum.all?(sub.topics, &Topic.within?(&1, allowed())) -> "topic_not_allowed"
          not connected? -> "broker_away"
          last == nil -> "ok"
          last.result == "limited" and used(sub, now) >= rate -> "limited"
          last.result == "failed" -> "failed"
          last.result == "starting" and DateTime.diff(now, last.at) > @starting_for -> "failed"
          task && task.status == "failed" -> "task_failed"
          true -> "ok"
        end

      %{
        id: sub.id,
        action: sub.action,
        topics: sub.topics,
        rate: "#{rate}/h",
        report: sub.report,
        state: state,
        last:
          last &&
            %{
              at: last.at |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
              result: last.result,
              messages: last.messages,
              error: last.error,
              task: task && %{id: task.id, name: task.name, status: task.status}
            }
      }
    end
  end

  defp used(sub, now), do: Start.count_since(sub.id, DateTime.add(now, -1, :hour))

  @doc "The connection to the broker: `connected`, `away`, or `none` when none is configured."
  def broker do
    if mqtt() == nil do
      "none"
    else
      try do
        if Connection.status() == :connected, do: "connected", else: "away"
      catch
        :exit, _reason -> "away"
      end
    end
  end

  @doc "The options of the subscriptions' store."
  def store_options do
    [
      name: Joseph.Subscriptions.Store,
      folder: :subscriptions,
      parser: Joseph.Subscriptions.Subscription,
      event: :subscriptions_changed,
      label: "Subscription",
      topic: topic(),
      poll_interval: Keyword.get(config(), :poll_interval, :timer.seconds(5))
    ]
  end

  defp config, do: Application.get_env(:joseph, :subscriptions, [])
end
