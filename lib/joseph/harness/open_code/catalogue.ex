defmodule Joseph.Harness.OpenCode.Catalogue do
  @moduledoc """
  The models OpenCode offers, and the variants (effort levels) each takes.

  They come from OpenCode itself, from `/api/model` of a private server
  (`Joseph.Harness.OpenCode.Server`), which answers with `data`, a list of
  models, each with its `providerID`, its `id`, a `status` (`active`,
  `beta`, `deprecated` and the like), `enabled` and `variants`, a list of
  `{"id": ...}`. OpenCode lists the models of the providers it is signed
  in to, and the free models of its own `opencode` provider. A model that
  is not enabled or is deprecated is left out. A model is named
  `<providerID>/<id>`, as OpenCode's own `--model` takes it.

  The answer also holds each provider's settings, keys among them, so
  only the fields above are read and nothing of it is logged.

  The list is kept for `@fresh_for` and then fetched again in the
  background, the old one standing in the meantime; the first call waits
  for it. When OpenCode cannot be read, or gives no model at all, a
  warning is logged, the last list stands (empty when there is none) and
  it is asked for again after `@retry_after`. A call that then has no
  list to give waits for that. A list that had not settled is used, with a
  warning, and asked for again after `@retry_after` too, but never takes
  the place of one that had.
  """

  alias Joseph.Harness.OpenCode.Server

  require Logger

  @fresh_for :timer.hours(6)
  @retry_after :timer.minutes(5)

  # The order effort levels are listed in; any other variant comes after
  # these, in the order OpenCode first gives it.
  @order ~w(none minimal low medium high xhigh max)

  @doc """
  The models: each a map with `:id` (`provider/model`), `:name` and
  `:efforts`, in OpenCode's order. Empty when nothing has ever been read.
  """
  def models do
    key = {__MODULE__, :models}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, nil) do
      {at, models, ttl, _settled?} when now - at < ttl ->
        models

      {at, [], _ttl, _settled?} ->
        fetch_once(key, at)

      {at, models, _ttl, _settled?} ->
        Task.start(fn -> refresh(key, at) end)
        models

      nil ->
        fetch_once(key, nil)
    end
  end

  @doc "Forgets the list, so that the next call fetches it again."
  def forget, do: :persistent_term.erase({__MODULE__, :models})

  @doc "Every effort level the models take, the usual ones first."
  def efforts(models) do
    known = models |> Enum.flat_map(& &1.efforts) |> Enum.uniq()
    Enum.filter(@order, &(&1 in known)) ++ Enum.reject(known, &(&1 in @order))
  end

  # `seen` is when the caller's empty list was stored, so that callers who
  # waited for another's fetch do not fetch again.
  defp fetch_once(key, seen) do
    :global.trans(
      {{__MODULE__, :fetch}, self()},
      fn ->
        case :persistent_term.get(key, nil) do
          {at, models, _ttl, _settled?} when at != seen -> models
          _none_or_seen -> store(key, fetch())
        end
      end,
      [node()]
    )
  end

  @doc false
  def refresh(key \\ {__MODULE__, :models}, seen) do
    lock = {{__MODULE__, :refreshing}, self()}

    if :global.set_lock(lock, [node()], 0) do
      try do
        case :persistent_term.get(key, nil) do
          {^seen, _models, _ttl, _settled?} -> store(key, fetch())
          _newer_or_none -> :ok
        end
      after
        :global.del_lock(lock, [node()])
      end
    end

    :ok
  end

  # What is kept: when, the list, for how long, and whether it had settled.
  defp store(key, {:ok, models}), do: keep(key, models, @fresh_for, true)

  defp store(key, {:unsettled, models}) do
    case :persistent_term.get(key, nil) do
      {_at, [_ | _] = settled, _ttl, true} -> keep(key, settled, @retry_after, true)
      _none_settled -> keep(key, models, @retry_after, false)
    end
  end

  defp store(key, :error) do
    case :persistent_term.get(key, nil) do
      {_at, models, _ttl, settled?} -> keep(key, models, @retry_after, settled?)
      nil -> keep(key, [], @retry_after, false)
    end
  end

  defp keep(key, models, ttl, settled?) do
    :persistent_term.put(key, {System.monotonic_time(:millisecond), models, ttl, settled?})
    models
  end

  defp fetch do
    config = Application.get_env(:joseph, Joseph.Harness.OpenCode, [])
    command = Keyword.get(config, :command, "opencode")

    case Joseph.Harness.OpenCode.command_dir() do
      {:ok, dir} ->
        case Server.models(command, dir, &listed/1) do
          {:ok, [_ | _] = models} -> {:ok, models}
          {:ok, []} -> unread("the list was empty")
          {:unsettled, [_ | _] = models, reason} -> unsettled(models, reason)
          {:unsettled, [], _reason} -> unread("the list was empty")
          {:error, reason} -> unread(reason)
        end

      # `command_dir/0` has logged why.
      {:error, _reason} ->
        :error
    end
  end

  defp unsettled(models, reason) do
    Logger.warning("OpenCode's model list had not settled (#{reason}); it is read again soon")
    {:unsettled, models}
  end

  defp unread(reason) do
    Logger.warning("OpenCode's model list could not be read (#{reason})")
    :error
  end

  defp listed(%{"data" => models} = answer) when is_list(models), do: parse(answer)
  defp listed(_answer), do: :error

  @doc "The models in an answer from `/api/model`."
  def parse(%{"data" => models}) when is_list(models) do
    for %{"id" => id, "providerID" => provider} = model <- models,
        is_binary(id) and id != "" and is_binary(provider) and provider != "",
        model["enabled"] != false,
        model["status"] != "deprecated" do
      efforts =
        for %{"id" => effort} <- List.wrap(model["variants"]), is_binary(effort), do: effort

      name = if is_binary(model["name"]), do: model["name"]
      %{id: provider <> "/" <> id, name: name, efforts: efforts}
    end
  end

  def parse(_answer), do: []
end
