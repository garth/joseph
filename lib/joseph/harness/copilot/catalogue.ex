defmodule Joseph.Harness.Copilot.Catalogue do
  @moduledoc """
  The models GitHub Copilot CLI offers the signed-in account, and the
  reasoning efforts each takes.

  They come from the CLI itself: `models.list` on its headless server
  (`Joseph.Harness.Copilot.Headless`), which gives each model's `id`, its
  `supportedReasoningEfforts` and a `policy` whose `state` is `enabled`,
  `disabled` or not given. A model whose policy is `disabled` is left out.
  The list is kept for `@fresh_for` and then fetched again in the
  background, the old one standing in the meantime; the first call waits
  for it. Should the server not answer, the list `copilot help config`
  prints under `model` is used, with no efforts known for any model, and
  the server is asked again after `@retry_after`.

  Copilot does not refuse a model it does not know: it says so on its
  screen and goes on with its default. So the list matters, and a session
  may only ask for a model in it.
  """

  require Logger

  @fresh_for :timer.hours(6)
  @retry_after :timer.minutes(5)

  @doc """
  The models: each a map with `:id`, `:name` and `:efforts`, in Copilot's
  order. Empty when nothing could be read.
  """
  def models do
    key = {__MODULE__, :models}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, nil) do
      {at, models, ttl} when now - at < ttl ->
        models

      {at, models, _ttl} ->
        refresh_later(key, at)
        models

      nil ->
        fetch_once(key)
    end
  end

  @doc "Forgets the list, so that the next call fetches it again."
  def forget, do: :persistent_term.erase({__MODULE__, :models})

  # The first callers wait for one fetch: whoever takes the lock first
  # fetches, and the others find the list it stored.
  defp fetch_once(key) do
    :global.trans(
      {{__MODULE__, :fetch}, self()},
      fn ->
        case :persistent_term.get(key, nil) do
          {_at, models, _ttl} -> models
          nil -> store(key, fetch())
        end
      end,
      [node()]
    )
  end

  # A stale list is fetched again in the background, by one process at a
  # time: the lock is taken by the process that fetches, so a second
  # caller meanwhile finds it held and leaves it.
  defp refresh_later(key, seen), do: Task.start(fn -> refresh(key, seen) end)

  @doc false
  # Fetches the list again for a caller that found the one stored at
  # `seen` stale, unless another process is fetching it, or has stored a
  # newer one (or forgotten it) since: a caller that looked just before
  # that store would otherwise fetch it all over again.
  def refresh(key \\ {__MODULE__, :models}, seen) do
    lock = {{__MODULE__, :refreshing}, self()}

    if :global.set_lock(lock, [node()], 0) do
      try do
        case :persistent_term.get(key, nil) do
          {^seen, _models, _ttl} -> store(key, fetch())
          _newer_or_none -> :ok
        end
      after
        :global.del_lock(lock, [node()])
      end
    end

    :ok
  end

  defp store(key, {:ok, models}) do
    :persistent_term.put(key, {System.monotonic_time(:millisecond), models, @fresh_for})
    models
  end

  defp store(key, {:fallback, models}) do
    :persistent_term.put(key, {System.monotonic_time(:millisecond), models, @retry_after})
    models
  end

  defp fetch do
    case Joseph.Harness.Copilot.Headless.call([{"models.list", %{}}]) do
      {:ok, [{:ok, %{"models" => models}}]} when is_list(models) ->
        {:ok, parse(models)}

      other ->
        Logger.warning("Copilot's model list could not be read (#{reason(other)})")
        {:fallback, help_models()}
    end
  rescue
    exception ->
      Logger.warning("Copilot's model list could not be read (#{inspect(exception.__struct__)})")
      {:fallback, []}
  end

  # Why the list could not be read, for the log. Copilot's own message
  # could hold anything, a token included, so it is masked and cut short.
  @doc false
  def reason({:error, reason}) when is_atom(reason), do: inspect(reason)
  def reason({:error, {:exited, status}}), do: "exited with #{inspect(status)}"
  def reason({:error, {kind, _detail}}) when is_atom(kind), do: inspect(kind)

  def reason({:ok, [{:error, message}]}) when is_binary(message) do
    masked = message |> Joseph.Transcript.redact() |> String.slice(0, 200)
    "the server said: " <> inspect(masked)
  end

  def reason(_other), do: "unexpected answer"

  @doc "The models in a `models.list` answer's `models`."
  def parse(models) when is_list(models) do
    for %{"id" => id} = model when is_binary(id) and id != "" <- models,
        get_in(model, ["policy", "state"]) != "disabled" do
      efforts =
        for effort <- List.wrap(model["supportedReasoningEfforts"]), is_binary(effort), do: effort

      %{id: id, name: model["name"], efforts: efforts}
    end
  end

  # The model names `copilot help config` lists under `model`, one to a
  # line in quotes.
  defp help_models do
    config = Application.get_env(:joseph, Joseph.Harness.Copilot, [])
    command = Keyword.get(config, :command, "copilot")

    case Joseph.Command.run(command, ["help", "config"], timeout: 15_000, stderr_to_stdout: true) do
      {text, 0} -> help_models(text)
      _ -> []
    end
  rescue
    _ -> []
  end

  @doc false
  def help_models(text) do
    text
    |> String.split("\n")
    |> Enum.drop_while(&(not String.starts_with?(String.trim(&1), "`model`:")))
    |> Enum.drop(1)
    |> Enum.take_while(&(&1 =~ ~r/^\s+- "/))
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/^\s+- "([^"]+)"/, line) do
        [_, id] -> [%{id: id, name: nil, efforts: []}]
        _ -> []
      end
    end)
  end
end
