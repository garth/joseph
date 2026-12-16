defmodule Joseph.Harness.OpenCode.Catalogue do
  @moduledoc """
  The models OpenCode offers, and the variants (effort levels) each takes.

  They come from OpenCode itself: `opencode api GET /api/model
  --standalone`, which answers with `data`, a list of models, each with
  its `providerID`, its `id`, a `status` (`active`, `beta`, `deprecated`
  and the like), `enabled` and `variants`, a list of `{"id": ...}`.
  OpenCode lists the models of the providers it is signed in to, and the
  free models of its own `opencode` provider. A model that is not enabled
  or is deprecated is left out. A model is named `<providerID>/<id>`, as
  OpenCode's own `--model` takes it.

  The answer also holds each provider's settings, keys among them, so
  only the fields above are read and nothing of it is logged.

  The list is kept for `@fresh_for` and then fetched again in the
  background, the old one standing in the meantime; the first call waits
  for it. When OpenCode does not answer, or its answer has no list of
  models, the list is empty and is asked for again after `@retry_after`.
  """

  require Logger

  @fresh_for :timer.hours(6)
  @retry_after :timer.minutes(5)

  # The order effort levels are listed in; any other variant comes after
  # these, in the order OpenCode first gives it.
  @order ~w(none minimal low medium high xhigh max)

  @doc """
  The models: each a map with `:id` (`provider/model`), `:name` and
  `:efforts`, in OpenCode's order. Empty when nothing could be read.
  """
  def models do
    key = {__MODULE__, :models}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, nil) do
      {at, models, ttl} when now - at < ttl ->
        models

      {at, models, _ttl} ->
        Task.start(fn -> refresh(key, at) end)
        models

      nil ->
        fetch_once(key)
    end
  end

  @doc "Forgets the list, so that the next call fetches it again."
  def forget, do: :persistent_term.erase({__MODULE__, :models})

  @doc "Every effort level the models take, the usual ones first."
  def efforts(models) do
    known = models |> Enum.flat_map(& &1.efforts) |> Enum.uniq()
    Enum.filter(@order, &(&1 in known)) ++ Enum.reject(known, &(&1 in @order))
  end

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

  @doc false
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

  defp store(key, :error) do
    :persistent_term.put(key, {System.monotonic_time(:millisecond), [], @retry_after})
    []
  end

  defp fetch do
    config = Application.get_env(:joseph, Joseph.Harness.OpenCode, [])
    command = Keyword.get(config, :command, "opencode")

    case Joseph.Harness.OpenCode.command_dir() do
      {:ok, dir} -> run(command, dir)
      {:error, _reason} -> :error
    end
  end

  defp run(command, dir) do
    case Joseph.Command.run(command, ["api", "GET", "/api/model", "--standalone"],
           timeout: 30_000,
           cd: dir
         ) do
      {output, 0} ->
        case Jason.decode(output) do
          {:ok, %{"data" => models} = answer} when is_list(models) ->
            {:ok, parse(answer)}

          {:ok, _answer} ->
            Logger.warning("OpenCode's model list could not be read (no list of models)")
            :error

          {:error, _} ->
            Logger.warning("OpenCode's model list could not be read (not JSON)")
            :error
        end

      {_output, status} when is_integer(status) ->
        Logger.warning("OpenCode's model list could not be read (exited with #{status})")
        :error

      :timeout ->
        Logger.warning("OpenCode's model list could not be read (it took too long)")
        :error
    end
  rescue
    exception ->
      Logger.warning("OpenCode's model list could not be read (#{inspect(exception.__struct__)})")
      :error
  end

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
