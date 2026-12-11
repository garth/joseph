defmodule Joseph.Harness.Fake do
  @moduledoc """
  A harness adapter for tests. It launches nothing.

  `observe/0` makes the adapter send each call to the test process as
  `{:harness, operation, session_id, argument}`. `fail/1` makes the named
  operations return an error, and `exited/1` sets what `status/1` reports.
  """

  @behaviour Joseph.Harness

  import Kernel, except: [send: 2]

  def observe do
    Application.put_env(:joseph, __MODULE__, observer: self())
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:joseph, __MODULE__) end)
  end

  def fail(operations), do: put(:fail, operations)
  def exited(exited?), do: put(:exited, exited?)

  @doc "Makes the adapter one that takes a message in the middle of a turn."
  def mid_turn(mid_turn?), do: put(:mid_turn, mid_turn?)

  @doc "Makes `interject/2` answer `{:hold, reason}`, or stops that with `nil`."
  def hold(reason), do: put(:hold, reason)

  @doc """
  Sets what `transcript/2` reads: a list of entries, as an adapter gives
  them to `Joseph.Transcript.add/2`, or `{:error, reason}`.
  """
  def log(entries), do: put(:log, entries)

  @doc "Sets what `screen/1` answers: the screen's text and its state, or `nil` for none."
  def shows(nil), do: put(:screen, nil)
  def shows(text, state \\ "prompt"), do: put(:screen, %{text: text, state: state})

  @impl true
  def start(session, brief, _context) do
    with :ok <- record(:start, session, brief), do: {:ok, "native-" <> session.id}
  end

  @impl true
  def resume(session, input, _context), do: record(:resume, session, input)

  @impl true
  def send(session, input), do: record(:send, session, input)

  @impl true
  def interject(session, input) do
    with :ok <- record(:interject, session, input) do
      if reason = config()[:hold], do: {:hold, reason}, else: :ok
    end
  end

  @impl true
  def interrupt(session), do: record(:interrupt, session, nil)

  # The compaction begins and ends when the test sends the `compacting`
  # and `compacted` signals, as the harness's hooks would.
  @impl true
  def compact(session, instructions), do: record(:compact, session, instructions)

  @impl true
  def withdraw_compact(session), do: record(:withdraw_compact, session, nil)

  @doc "Sets what `compact_failure/2` finds: why a compaction was turned down, or `nil`."
  def refuses_compact(message), do: put(:compact_failure, message)

  # The observer is told from when the server asks.
  @impl true
  def compact_failure(session, since) do
    if observer = config()[:observer],
      do: Kernel.send(observer, {:harness, :compact_failure, session.id, since})

    config()[:compact_failure]
  end

  @impl true
  def stop(session) do
    record(:stop, session, nil)
    :ok
  end

  @impl true
  def status(_session), do: if(config()[:exited], do: :exited, else: :running)

  @impl true
  def capabilities do
    %{
      mcp: true,
      resume: true,
      structured_output: false,
      mid_turn_input: config()[:mid_turn] == true
    }
  end

  @impl true
  def transcript(_session, opts) do
    case config()[:log] do
      nil ->
        {:error, :missing}

      {:error, reason} ->
        {:error, reason}

      entries ->
        window = Enum.reduce(entries, Joseph.Transcript.new(opts), &Joseph.Transcript.add(&2, &1))
        {:ok, window |> Joseph.Transcript.finish() |> Map.put(:skipped, 0)}
    end
  end

  @impl true
  def screen(_session) do
    case config()[:screen] do
      nil -> {:error, :gone}
      screen -> {:ok, screen}
    end
  end

  # A harness's own signal: `model_failed` means a failed turn when its
  # data says the request was the last try, and nothing otherwise, as
  # Codex's does.
  @impl true
  def signal(_session, "model_failed", %{"final" => true} = data),
    do: {:ok, "turn_failed", data}

  def signal(_session, "model_failed", _data), do: :ignore
  def signal(_session, event, data), do: {:ok, event, data}

  # A harness that names its own ID for a session in a signal, as Codex does.
  @impl true
  def native_session_id(_session, data), do: data["native_session_id"]

  @impl true
  def options do
    %{
      models: config()[:models] || ~w(fable opus sonnet haiku),
      model_pattern: ~r/\Aclaude-/,
      model_hint: "or a full model name beginning claude-",
      efforts: ~w(low medium high xhigh max)
    }
  end

  @doc """
  Sets what the agent runs with, as the harness would find it for itself
  with no signal to go by: a map with `"model"`, `"effort"` or both.
  """
  def runs_with(settings), do: put(:in_use, settings)

  # A test's signal says outright what is in use. Without one, it is what
  # `runs_with/1` set.
  @impl true
  def in_use(_session, data) do
    data = Map.merge(config()[:in_use] || %{}, data)

    for {key, name} <- [model: "model", effort: "effort"],
        is_binary(data[name]),
        into: %{},
        do: {key, data[name]}
  end

  @doc "Sets when the agent's terminal last showed anything, for `last_output/1`."
  def output_at(at), do: put(:output_at, at)

  @impl true
  def last_output(_session), do: config()[:output_at]

  # A test's notification says outright that the agent waits, with `waiting`.
  @impl true
  def waiting_at(_session, %{"waiting" => kind} = data) when is_binary(kind),
    do: %{kind: kind, message: data["message"]}

  def waiting_at(_session, _data), do: nil

  @doc "Sets what `screen_waiting/1` finds on the screen: `kind` and `message`, or `nil`."
  def waits_at(nil), do: put(:screen_waiting, nil)
  def waits_at(kind, message \\ nil), do: put(:screen_waiting, %{kind: kind, message: message})

  @impl true
  def screen_waiting(_session), do: config()[:screen_waiting]

  @doc "Sets the last lines on the agent's screen, for `screen_tail/1`."
  def tail(text), do: put(:screen_tail, text)

  @impl true
  def screen_tail(_session), do: config()[:screen_tail]

  @doc """
  Runs `fun` with the session in the middle of each call of `operation`,
  and sends the observer what it returns as `{:harness, :during,
  operation, result}`: what the server had done by the time it called.
  """
  def during(operation, fun), do: put(:during, {operation, fun})

  defp record(operation, session, argument) do
    if observer = config()[:observer] do
      Kernel.send(observer, {:harness, operation, session.id, argument})

      with {^operation, fun} <- config()[:during],
           do: Kernel.send(observer, {:harness, :during, operation, fun.(session)})
    end

    if operation in (config()[:fail] || []), do: {:error, :fake_failure}, else: :ok
  end

  defp config, do: Application.get_env(:joseph, __MODULE__, [])

  defp put(key, value) do
    Application.put_env(:joseph, __MODULE__, Keyword.put(config(), key, value))
  end
end
