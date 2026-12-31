defmodule Joseph.Harness.Fake do
  @moduledoc """
  A harness adapter for tests. It launches nothing.

  `observe/0` makes the adapter send each call to the test process as
  `{:harness, operation, session_id, argument}`, where a `send/3` that
  checks the prompt first is the operation `:send_checked`. `fail/1` makes the named
  operations return an error, and `exited/1` sets what `status/1` reports
  (`true` for `:exited`, `:unknown` for a check that failed).
  """

  @behaviour Joseph.Harness

  import Kernel, except: [send: 2]

  def observe do
    Application.put_env(:joseph, __MODULE__, observer: self())
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:joseph, __MODULE__) end)
  end

  def fail(operations), do: put(:fail, operations)

  @doc "Makes `resume/3` return `{:error, reason}`, or stops that with `nil`."
  def refuse_resume(reason), do: put(:refuse_resume, reason)
  def exited(exited?), do: put(:exited, exited?)

  @doc "Makes the named operations return `{:error, :timeout}`, as a terminal that hangs does."
  def times_out(operations), do: put(:times_out, operations)

  @doc "Makes a launch take `ms` milliseconds."
  def slow_start(ms), do: put(:slow_start, ms)

  @doc "Makes each `send` take `ms` milliseconds."
  def slow_send(ms), do: put(:slow_send, ms)

  @doc "Makes the adapter one that takes a message in the middle of a turn."
  def mid_turn(mid_turn?), do: put(:mid_turn, mid_turn?)

  @doc "Makes `interject/3` answer `{:hold, reason}`, or stops that with `nil`."
  def hold(reason), do: put(:hold, reason)

  @doc "Makes `send/3` answer `{:hold, reason}`, or stops that with `nil`."
  def hold_send(reason), do: put(:hold_send, reason)

  @doc "Makes `send/3` and `interject/3` answer that nobody knows whether it arrived."
  def unsure(unsure?), do: put(:unsure, unsure?)

  @doc """
  Sets what `transcript/2` reads: a list of entries, as an adapter gives
  them to `Joseph.Transcript.add/2`, or `{:error, reason}`.
  """
  def log(entries), do: put(:log, entries)

  @doc "Sets what `screen/1` answers: the screen's text and its state, or `nil` for none."
  def shows(nil), do: put(:screen, nil)
  def shows(text, state \\ "prompt"), do: put(:screen, %{text: text, state: state})

  @doc """
  Makes the adapter one that can start its agent in the sandbox
  (`Joseph.Sandbox`). A launch in one is then sent to the observer as
  `{:harness, :sandboxed, session_id, sandbox}`, before the launch itself.
  """
  def sandbox(sandbox?), do: put(:sandbox, sandbox?)

  @impl true
  def start(session, brief, context) do
    Process.sleep(config()[:slow_start] || 0)
    sandboxed(session, context)

    with :ok <- record(:start, session, brief), do: {:ok, "native-" <> session.id}
  end

  @impl true
  def resume(session, input, context) do
    sandboxed(session, context)

    with :ok <- record(:resume, session, input) do
      if reason = config()[:refuse_resume], do: {:error, reason}, else: :ok
    end
  end

  defp sandboxed(session, context) do
    with %Joseph.Sandbox{} = sandbox <- context[:sandbox],
         observer when is_pid(observer) <- config()[:observer],
         do: Kernel.send(observer, {:harness, :sandboxed, session.id, sandbox})
  end

  @impl true
  def send(session, input, opts) do
    Process.sleep(config()[:slow_send] || 0)
    give(if(opts[:check], do: :send_checked, else: :send), :hold_send, session, input, opts)
  end

  @impl true
  def interject(session, input, opts), do: give(:interject, :hold, session, input, opts)

  defp give(operation, hold, session, input, opts) do
    with :ok <- record(operation, session, input) do
      if reason = config()[hold] do
        {:hold, reason}
      else
        opts[:typing].()
        if config()[:unsure], do: :unsure, else: :ok
      end
    end
  end

  @doc "Sets what `last_launch/1` answers, such as `{:ran, note}`."
  def launched(answer), do: put(:last_launch, answer)

  @impl true
  def last_launch(_session), do: config()[:last_launch] || :none

  @doc """
  Sets what `terminal_since/1` answers: `:none` for a terminal server that
  has gone, or the time it started. Without it, it has been up all along.
  """
  def terminal_since_is(answer), do: put(:terminal_since, answer)

  @impl true
  def terminal_since(_session), do: config()[:terminal_since] || {:ok, ~U[2000-01-01 00:00:00Z]}

  @impl true
  def interrupt(session), do: record(:interrupt, session, nil)

  @impl true
  def stop(session), do: record(:stop, session, nil)

  @impl true
  def status(_session) do
    case config()[:exited] do
      true -> :exited
      :unknown -> :unknown
      _ -> :running
    end
  end

  @impl true
  def capabilities do
    %{
      mcp: true,
      resume: true,
      structured_output: false,
      mid_turn_input: config()[:mid_turn] == true,
      sandbox: config()[:sandbox] == true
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

  # One whose outcome is not known yet is passed again (`:again`) until
  # `settles/1` says how it ends.
  def signal(session, "model_failed", %{"pending" => true} = data) do
    if observer = config()[:observer] do
      Kernel.send(observer, {:harness, :signal, session.id, session.turn_started_at})
    end

    case config()[:settles] do
      nil -> :again
      :failed -> {:ok, "turn_failed", data}
      :ignore -> :ignore
    end
  end

  def signal(_session, "model_failed", _data), do: :ignore
  def signal(_session, event, data), do: {:ok, event, data}

  @doc "How a pending `model_failed` turns out: `:failed`, `:ignore` or `nil` (not yet)."
  def settles(outcome), do: put(:settles, outcome)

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

  @impl true
  def answer_prompt(session, request, decision) do
    result = record(:answer_prompt, session, {request, decision})
    if error = config()[:answer_prompt_error], do: {:error, error}, else: result
  end

  @doc "Makes `answer_prompt/3` fail with `reason` (`nil` to stop)."
  def prompt_error(reason), do: put(:answer_prompt_error, reason)

  defp record(operation, session, argument) do
    if observer = config()[:observer] do
      Kernel.send(observer, {:harness, operation, session.id, argument})
    end

    cond do
      operation in (config()[:times_out] || []) -> {:error, :timeout}
      operation in (config()[:fail] || []) -> {:error, :fake_failure}
      true -> :ok
    end
  end

  defp config, do: Application.get_env(:joseph, __MODULE__, [])

  defp put(key, value) do
    Application.put_env(:joseph, __MODULE__, Keyword.put(config(), key, value))
  end
end
