defmodule Joseph.Subscriptions do
  @moduledoc """
  Subscriptions: MQTT topic filters the server listens to, each with
  what to do when a message arrives. The design is in
  `docs/subscriptions-plan.md`; so far only notifying the user is built
  (`Joseph.Subscriptions.Subscription`).

  A subscription is a file in the vault's `subscriptions/` folder, read
  by a `Joseph.Schedules.Store` of its own (`Joseph.Subscriptions.Store`).
  The server connects to one broker (`Joseph.Subscriptions.Connection`)
  and hands each message to `Joseph.Subscriptions.Dispatcher`.

  Configuration, under `config :joseph, :subscriptions`:

    * `:topics`, the filters a subscription may use, every topic it
      listens to being within one of them. With none, no subscription
      is used.
    * `:mqtt`, the broker: `:url` (`mqtt://host:port`), `:username`,
      `:password_file`, `:client_id` (default `joseph`), and
      `:keep_alive` in seconds (default 60). With no `:url` the server
      does not connect.
    * `:max_rate`, the most notifications one subscription may send in
      an hour, whatever its file's `rate` says (default 12);
    * `:total_rate`, the most all subscriptions together may send in an
      hour (default 30);
    * `:poll_interval`, how often the folder is read (default 5 s,
      `nil` in tests).
  """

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
