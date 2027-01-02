defmodule JosephWeb.DictationChannel do
  @moduledoc """
  One dictation: the page streams the microphone's audio here and gets
  the text back (`Joseph.Dictation`).

  The topic is `dictation:<id>`, with an ID the page chose for this
  recording and keeps for every connection it makes. Joining takes a
  token from `token/1`, which the page asks its LiveView for just before
  (the `dictation_token` event, answered by
  `JosephWeb.DictationHook`). The token names the device and lasts five
  minutes, and the device must still be logged in, so a revoked device
  cannot start a dictation. Logging the device out ends one that is open,
  with the error `unauthorised`.

  A channel that loses its connection ends, and its audio with it. The
  page still has the recording, so it joins again with a new token and
  sends every frame again from 0, and the `stop` if the recording has
  ended. Its join says how long ago the recording began (`age`, in
  milliseconds), and audio for that long, up to the longest a dictation
  may be, may come at once without being `too_fast`.

  A device has one dictation at a time, and the one that began last
  wins. A join replaces the dictation the device has open, which ends
  with `replaced`: after a silent drop that is often the same
  recording's earlier connection, which lives on until the transport
  times out. A join of another recording that began before the open one
  is refused with `replaced` instead, so a recording that finds its
  connection again in one tab does not take a newer one from another.

  The age is the page's word, and a page of a logged-in device could say
  any. It decides only between that device's own dictations, and how
  fast audio may come: every dictation still ends at the longest it may
  be, in bytes and in frames, whatever its join says.

  Messages:

      page -> server  "audio"  binary: 4-byte frame number (big-endian,
                               from 0) and 16 kHz mono 16-bit PCM, about
                               100 ms; a frame number already seen is
                               ignored
      server -> page  "ack"    %{upto: n}, every ten frames
      server -> page  "interim" %{seq: n, stable: text, tentative: text},
                               live text while the user speaks (see
                               below), never after "final" or "error"
      page -> server  "quiet"  %{"seq" => n, "ms" => quiet}: a dictation
                               that a pause ends has heard a short quiet
                               after speech, this many milliseconds so
                               far (see below)
      server -> page  "turn"   %{seq: n, verdict: verdict, wait: ms}:
                               how long that quiet is to last before the
                               dictation ends, when the server acts on
                               its verdicts
      page -> server  "speech" speech began again after a "quiet"
      page -> server  "stopping"  the user has stopped: no more live
                               passes, so none holds up the final one;
                               %{"why" => what stopped it, "trace" =>
                               ["event@ms", ...]}, which is logged
      page -> server  "stop"   %{"last" => n}, the last frame's number
      server -> page  "limit"  the dictation has reached its longest: the
                               server transcribes what it has and takes no
                               more audio
      server -> page  "final"  %{text: text}, with `proof`, a nonce, for
                               a dictation of the assistant gesture on a
                               phone that can show it is unlocked (see
                               below)
      page -> server  "quick"  after "final", for a request spoken at a
                               locked phone: may it be answered without
                               an unlock? Answered %{lane: "quick",
                               kind: kind, answer: answer} or
                               %{lane: "unlock"} (see below)
      page -> server  "cancel"
      server -> page  "error"  %{reason: reason}

  Reasons: `replaced` (a newer dictation of the device has started, or
  has the device already),
  `too_long` (frames but no audio), `too_fast`, `bad_frame`,
  `frames_missing`, `unauthorised`, `engine_down`, `engine_failed`,
  `timeout`. After an error, a `final` or a `cancel` the channel closes. A
  `stop` after the server has stopped by itself is answered `:ok`.

  Live text: when `Joseph.Dictation.interim?/0`, the join's reply has
  `interim: true`, and while the audio comes the channel runs a live pass
  each time `:interim_every` milliseconds of new audio have come, one at
  a time, over the part of the audio not yet settled
  (`Joseph.Dictation.Interim`). A pass the GPU queue refuses because it is
  busy, or that fails, is skipped: the next comes after the same wait.
  `stable` is the text two passes agreed on, which a later `interim` only
  adds to, and `tentative` the rest of the last pass. `seq` counts up from
  1. Live text is never the dictation's text: `final` replaces it. A
  `stopping`, a `stop` or the limit ends live passes, and a pass still
  running at `stop` is stopped.

  The end of speech: when `Joseph.Dictation.Turn.enabled?/0`, the join's
  reply has `turn: true`, and the page of a dictation that a pause ends
  sends `quiet` when it has heard a short quiet after speech, with a
  number of its own that counts up. The last eight seconds of the audio
  before that quiet go to the turn model, and the live text may veto an end
  (`Joseph.Dictation.Turn`). Live text is up to a second behind the speech,
  so a `quiet` also starts a live pass, and the verdict waits up to 800 ms
  for the text to have the last words. When the server acts on verdicts it pushes
  `turn` with the page's number, the verdict (`"finished"`, `"unsure"`
  or `"unfinished"`) and the quiet to wait in all, in milliseconds, or
  `nil` for the page's own. In shadow mode it pushes nothing. Either way
  one line is logged for each verdict once what followed is known: the
  page's `speech`, or the end of the dictation. A `quiet` while the model
  still works on the one before replaces it, and one the model cannot
  answer in time gets the verdict `"unsure"`.

  The quick lane: when `Joseph.QuickAnswers.enabled?/0`, the join's reply
  has `quick: true`, and after `final` the page may ask `quick` once. The
  question carries no text: the lane is given the words this channel got
  from Whisper, so that nothing a page sends can be answered in their
  place. The reply is the answer, or `%{lane: "unlock"}` for everything
  the lane refuses, cannot do or does not finish in nine seconds, with no
  reason given. The exchange is kept nowhere.

  Proof of unlock: a page that joins with `assist: true` says the phone's
  assistant gesture started the dictation. If the device's app has given
  an unlock key, the final text then carries `proof`, a nonce from
  `Joseph.Phone.Unlock.issue/1`, which the app signs once the phone is
  unlocked and the page sends with the words. A page that leaves `assist`
  out gets no nonce, and a send it then marks as the gesture's is
  refused.

  The audio is kept in this process's memory and dropped when it ends.
  Nothing here writes it to disk or logs the words.
  """

  # Phoenix logs every incoming message with its payload at debug level.
  # Here that is ten lines a second, each with the start of a frame of
  # audio, so this channel leaves it out.
  use Phoenix.Channel, log_handle_in: false

  alias Joseph.{Auth, Dictation, QuickAnswers}
  alias Joseph.Dictation.{Checker, Correction, Interim, Turn, Vocabulary}

  @salt "dictation"
  @max_age 300
  @max_frame Dictation.bytes_per_second()
  # Frames may come faster than real time for a moment (after a stall in
  # the page, or a resend), but not by more than this many seconds.
  @slack_seconds 10
  @ack_every 10
  # Frames of 50 ms on average at the least: more frames than this for the
  # longest dictation end it, so tiny frames cannot fill the process.
  @frames_per_second 20
  # How long the channel waits for the page to leave after the final text.
  @linger 30_000
  # How often the device is looked up again, in case the broadcast of its
  # logout never came.
  @recheck 30_000
  # The page's account of a stop (log_stop/2): at most this many events,
  # each a short name and a time.
  @trace_max 32
  @trace_word ~r/\A[a-z0-9_-]{1,32}\z/
  @trace_entry ~r/\A[a-z0-9_-]{1,32}@-?\d{1,7}\z/
  # The page may ask about a quiet this often at the most, over the
  # longest dictation: a quiet needs speech before it and 300 ms of its own.
  @turns_per_second 2
  # Milliseconds of the quiet left on the audio the turn model hears.
  @quiet_kept 60
  # The longest a verdict waits for live text that has the last words. The
  # page asks at 300 ms of quiet and ends by itself at 1.5 s.
  @text_wait 800

  require Logger

  @doc "The token a page of `device_id` needs to start a dictation."
  def token(device_id), do: Phoenix.Token.sign(JosephWeb.Endpoint, @salt, device_id)

  @impl true
  def join("dictation:" <> id, %{"token" => token} = params, socket)
      when byte_size(id) in 1..64 and is_binary(token) do
    now = System.monotonic_time(:millisecond)
    began = now - age(params)

    with {:ok, device} <-
           Phoenix.Token.verify(JosephWeb.Endpoint, @salt, token, max_age: @max_age),
         # Subscribed first, so that a logout after the check is seen.
         :ok <- JosephWeb.Endpoint.subscribe(Auth.live_socket_id(device)),
         true <- Auth.check_in(device),
         {:ok, _owner} <- register(device, id, began) do
      Process.send_after(self(), :too_long, :timer.seconds(Dictation.max_seconds() + 30))
      check_later()
      wake()

      socket =
        assign(socket,
          device: device,
          context: context(params),
          frames: [],
          next: 0,
          bytes: 0,
          # Where the count of how fast audio may come starts (allowed/1):
          # a page whose connection dropped sends the whole recording
          # again. No recording is longer than a dictation may be.
          started: max(began, now - Dictation.max_seconds() * 1000),
          state: :recording,
          task: nil,
          interim?: Dictation.interim?(),
          interim_every:
            div(Dictation.config()[:interim_every] * Dictation.bytes_per_second(), 1000),
          interim: Interim.new(),
          interim_task: nil,
          interim_from: 0,
          interim_seq: 0,
          interim_text: %{stable: "", tentative: ""},
          prompt: nil,
          stopping: false,
          turn?: Turn.enabled?(),
          turn_task: nil,
          turn: nil,
          unjudged: nil,
          turns: 0,
          final: nil,
          quick: nil,
          # Whether the page says the phone's assistant gesture started
          # this dictation.
          assist?: params["assist"] == true
        )

      {:ok,
       %{
         sample_rate: Dictation.sample_rate(),
         max_seconds: Dictation.max_seconds(),
         interim: socket.assigns.interim?,
         turn: socket.assigns.turn?,
         quick: QuickAnswers.enabled?()
       }, socket}
    else
      {:error, {:already_registered, _pid}} -> {:error, %{reason: "busy"}}
      {:error, :newer} -> {:error, %{reason: "replaced"}}
      _ -> {:error, %{reason: "unauthorised"}}
    end
  end

  def join(_topic, _params, _socket), do: {:error, %{reason: "unauthorised"}}

  # The local model may have gone to sleep. Asking it for one token while
  # the user speaks loads it again in time for the correction pass. It runs
  # beside the GPU queue: loading is mostly copying, and a dictation's
  # final pass must not wait behind it.
  defp wake do
    if Correction.enabled?(:local) do
      Task.Supervisor.start_child(Joseph.Dictation.TaskSupervisor, &Checker.wake_now/0)
    end
  end

  # One dictation per device, and the one that began last wins. A join
  # replaces the one before: after a silent network drop the old channel
  # lives on until the transport times out, and the user would otherwise
  # be told "busy" for up to a minute. Only another recording that began
  # before the open one is refused: it is an old one that has found its
  # connection again, in another tab.
  defp register(device, id, began) do
    case Registry.register(Joseph.Dictation.Registry, device, {id, began}) do
      {:error, {:already_registered, old}} ->
        if newer?(device, id, began) do
          {:error, :newer}
        else
          ref = Process.monitor(old)
          send(old, :replaced)

          receive do
            {:DOWN, ^ref, :process, _pid, _reason} -> :ok
          after
            2000 -> Process.demonitor(ref, [:flush])
          end

          Registry.register(Joseph.Dictation.Registry, device, {id, began})
        end

      result ->
        result
    end
  end

  # Whether the device's open dictation is another recording that began
  # after this one.
  defp newer?(device, id, began) do
    case Registry.lookup(Joseph.Dictation.Registry, device) do
      [{_pid, {open, since}}] -> open != id and since > began
      _ -> false
    end
  end

  # The task the user is looking at helps Whisper with its name.
  defp context(%{"session" => session}) when is_binary(session) do
    case Ecto.UUID.cast(session) do
      {:ok, id} -> %{session_id: id}
      :error -> %{}
    end
  end

  defp context(_params), do: %{}

  # How long ago the page says its recording began, in milliseconds. A
  # day is more than any recording waits.
  defp age(%{"age" => age}) when is_integer(age) and age > 0, do: min(age, 86_400_000)
  defp age(_params), do: 0

  @impl true
  def handle_in(
        "audio",
        {:binary, <<n::32, pcm::binary>>},
        %{assigns: %{state: :recording}} = socket
      )
      when byte_size(pcm) > 0 and byte_size(pcm) <= @max_frame and rem(byte_size(pcm), 2) == 0 do
    %{next: next, bytes: bytes} = socket.assigns

    cond do
      n < next ->
        {:noreply, socket}

      n > next ->
        fail(socket, "frames_missing")

      bytes + byte_size(pcm) > Dictation.max_seconds() * Dictation.bytes_per_second() ->
        at_limit(socket)

      n >= Dictation.max_seconds() * @frames_per_second ->
        fail(socket, "too_long")

      bytes + byte_size(pcm) > allowed(socket) ->
        fail(socket, "too_fast")

      true ->
        socket =
          assign(socket,
            frames: [pcm | socket.assigns.frames],
            next: n + 1,
            bytes: bytes + byte_size(pcm)
          )

        if rem(n + 1, @ack_every) == 0, do: push(socket, "ack", %{upto: n})
        {:noreply, interim(socket)}
    end
  end

  def handle_in("audio", _payload, %{assigns: %{state: :recording}} = socket),
    do: fail(socket, "bad_frame")

  def handle_in("audio", _payload, socket), do: {:noreply, socket}

  def handle_in("stop", %{"last" => last}, %{assigns: %{state: :recording}} = socket)
      when is_integer(last) do
    cond do
      last != socket.assigns.next - 1 ->
        {:reply, {:error, %{reason: "frames_missing", upto: socket.assigns.next - 1}}, socket}

      true ->
        case transcribe(socket) do
          {:noreply, socket} -> {:reply, :ok, socket}
          stop -> stop
        end
    end
  end

  # The server stopped by itself, at the limit: the page's stop is late.
  def handle_in("stop", _params, %{assigns: %{state: state}} = socket)
      when state in [:transcribing, :correcting, :done],
      do: {:reply, :ok, socket}

  def handle_in("stop", _params, socket),
    do: {:reply, {:error, %{reason: "bad_request"}}, socket}

  def handle_in("stopping", params, socket) do
    log_stop(params, socket)
    {:noreply, socket |> settle_turn({:ended, ended(params["why"])}) |> assign(stopping: true)}
  end

  def handle_in("cancel", _params, socket) do
    socket = settle_turn(socket, {:ended, :cancel})
    {:stop, :normal, :ok, assign(stop_interim(socket), frames: [], state: :done)}
  end

  # A short quiet after speech, in a dictation that a pause ends: the turn
  # model is asked whether the speaker has finished.
  def handle_in("quiet", %{"seq" => seq} = params, %{assigns: %{state: :recording}} = socket)
      when is_integer(seq) and seq >= 0 do
    %{assigns: assigns} = socket = settle_turn(socket, {:ended, :superseded})
    heard = assigns.bytes - quiet_bytes(params["ms"], assigns.bytes)

    if assigns.turn? and not assigns.stopping and heard > 0 and
         assigns.turns < @turns_per_second * Dictation.max_seconds() do
      # The model hears the audio up to where the speech stopped: it was
      # trained on speech that ends at the last word, and with the quiet
      # left on it took more unfinished sentences for finished ones.
      size = min(heard, Turn.window_bytes())
      pcm = binary_part(window(assigns.frames, size + assigns.bytes - heard), 0, size)

      task =
        Task.Supervisor.async_nolink(Joseph.Dictation.TaskSupervisor, fn ->
          Turn.probability(pcm)
        end)

      asked = %{
        seq: seq,
        heard: heard,
        at: System.monotonic_time(:millisecond),
        at_ms: div(assigns.bytes * 1000, Dictation.bytes_per_second())
      }

      socket = assign(socket, turn_task: {task, asked}, turns: assigns.turns + 1)
      {:noreply, if(up_to_date?(socket, heard), do: socket, else: interim(socket, :now))}
    else
      {:noreply, socket}
    end
  end

  def handle_in("quiet", _params, socket), do: {:noreply, socket}

  # Speech began again: what the verdict was worth is known now.
  def handle_in("speech", _params, socket) do
    since =
      case socket.assigns.turn do
        %{at: at} -> System.monotonic_time(:millisecond) - at
        nil -> 0
      end

    {:noreply, settle_turn(socket, {:resumed, since})}
  end

  # The quick lane, once for a dictation: whether its words can be
  # answered without an unlock. The words are the ones this channel got
  # from Whisper and sent as "final", and nothing in the question is read.
  def handle_in("quick", _params, %{assigns: %{final: text, quick: nil}} = socket)
      when is_binary(text) do
    %{device: device, context: context} = socket.assigns

    if QuickAnswers.enabled?() and Auth.active_device?(device) do
      task =
        Task.Supervisor.async_nolink(Joseph.Dictation.TaskSupervisor, fn ->
          QuickAnswers.answer(text, device: device, context: context)
        end)

      # The page waits a second longer than this before it asks for the
      # unlock by itself.
      timer = Process.send_after(self(), :quick_late, QuickAnswers.config()[:wait])
      {:noreply, assign(socket, quick: {task, socket_ref(socket), timer})}
    else
      {:reply, {:ok, %{lane: "unlock"}}, assign(socket, quick: :asked)}
    end
  end

  # Before the final text, or a second time.
  def handle_in("quick", _params, socket), do: {:reply, {:ok, %{lane: "unlock"}}, socket}

  def handle_in(_event, _params, socket), do: {:reply, {:error, %{reason: "bad_request"}}, socket}

  @impl true
  def handle_info(
        {ref, result},
        %{assigns: %{interim_task: {%Task{ref: ref}, seconds}}} = socket
      ) do
    Process.demonitor(ref, [:flush])
    socket = assign(socket, interim_task: nil)

    case result do
      {:ok, words} when socket.assigns.state == :recording ->
        socket = show_interim(socket, Interim.update(socket.assigns.interim, words, seconds))
        {:noreply, text_came(socket)}

      # Busy, failed or too late: this one is skipped.
      _ ->
        {:noreply, judge(socket)}
    end
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{assigns: %{interim_task: {%Task{ref: ref}, _seconds}}} = socket
      ),
      do: {:noreply, socket |> assign(interim_task: nil) |> judge()}

  def handle_info(
        {ref, result},
        %{assigns: %{task: %Task{ref: ref}, state: :transcribing}} = socket
      ) do
    Process.demonitor(ref, [:flush])
    socket = assign(socket, task: nil, state: :done)

    case result do
      {:ok, text} ->
        correcting = text != "" and Correction.enabled?()
        push(socket, "final", final(socket, text, correcting))
        socket = assign(socket, final: text)
        # The device may start its next dictation while this one is
        # corrected.
        Registry.unregister(Joseph.Dictation.Registry, socket.assigns.device)

        if correcting do
          context = socket.assigns.context

          task =
            Task.Supervisor.async_nolink(Joseph.Dictation.TaskSupervisor, fn ->
              Correction.correct(text, context)
            end)

          {:noreply, assign(socket, task: task, state: :correcting)}
        else
          Process.send_after(self(), :linger, @linger)
          {:noreply, socket}
        end

      {:error, reason} ->
        fail(socket, reason)
    end
  end

  def handle_info(
        {ref, result},
        %{assigns: %{task: %Task{ref: ref}, state: :correcting}} = socket
      ) do
    Process.demonitor(ref, [:flush])
    push(socket, "corrections", corrections(result))
    Process.send_after(self(), :linger, @linger)
    {:noreply, assign(socket, task: nil, state: :done)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{assigns: %{task: %Task{ref: ref}, state: :correcting}} = socket
      ) do
    push(socket, "corrections", %{text: nil, changes: []})
    Process.send_after(self(), :linger, @linger)
    {:noreply, assign(socket, task: nil, state: :done)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{assigns: %{task: %Task{ref: ref}}} = socket
      ),
      do: fail(socket, "engine_failed")

  def handle_info(
        {ref, result},
        %{assigns: %{turn_task: {%Task{ref: ref}, asked}}} = socket
      ) do
    Process.demonitor(ref, [:flush])
    socket = assign(socket, turn_task: nil)

    if socket.assigns.state == :recording and not socket.assigns.stopping do
      {:noreply, turn(socket, asked, result)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{assigns: %{turn_task: {%Task{ref: ref}, _asked}}} = socket
      ),
      do: {:noreply, assign(socket, turn_task: nil)}

  def handle_info({ref, result}, %{assigns: %{quick: {%Task{ref: ref}, from, timer}}} = socket) do
    Process.demonitor(ref, [:flush])
    Process.cancel_timer(timer)

    answer =
      case result do
        {:quick, kind, answer} -> %{lane: "quick", kind: to_string(kind), answer: answer}
        _unlock -> %{lane: "unlock"}
      end

    reply(from, {:ok, answer})
    {:noreply, assign(socket, quick: :asked)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{assigns: %{quick: {%Task{ref: ref}, _from, _timer}}} = socket
      ),
      do: {:noreply, quick_unlock(socket)}

  def handle_info({:text_late, seq}, %{assigns: %{unjudged: {%{seq: seq}, _, _}}} = socket),
    do: {:noreply, judge(socket)}

  def handle_info(:quick_late, socket), do: {:noreply, quick_unlock(socket)}

  def handle_info(:too_long, %{assigns: %{state: :recording}} = socket), do: at_limit(socket)

  def handle_info(:linger, socket), do: {:stop, :normal, quick_unlock(socket)}

  # A newer dictation of the same device has started.
  def handle_info(:replaced, socket), do: fail(socket, "replaced")

  # The device has been logged out. What it said is dropped, and work on it
  # stops with this process (`terminate/2`).
  def handle_info(%Phoenix.Socket.Broadcast{event: "disconnect"}, socket),
    do: fail(socket, "unauthorised")

  def handle_info(:check_device, socket) do
    if Auth.check_in(socket.assigns.device) do
      check_later()
      {:noreply, socket}
    else
      fail(socket, "unauthorised")
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # The gesture's words are sent to Joseph only with proof that the phone
  # is unlocked, when the device's app can give it: the nonce to sign goes
  # with the text (`Joseph.Phone.Unlock`).
  defp final(%{assigns: %{assist?: true, device: device}}, text, correcting) when text != "" do
    case Joseph.Phone.Unlock.issue(device) do
      nil -> %{text: text, correcting: correcting}
      nonce -> %{text: text, correcting: correcting, proof: nonce}
    end
  end

  defp final(_socket, text, correcting), do: %{text: text, correcting: correcting}

  defp check_later do
    every = Application.get_env(:joseph, __MODULE__, [])[:recheck] || @recheck
    Process.send_after(self(), :check_device, every)
  end

  defp corrections(%{text: text, changes: changes} = result) do
    %{
      text: text,
      changes: Enum.map(changes, &Map.take(&1, [:from, :to, :at, :by])),
      fallback: result[:fallback]
    }
  end

  @impl true
  def terminate(_reason, socket) do
    # A dictation cancelled or cut off while Whisper works: the work stops
    # too. The GPU queue drops the job if it has not started.
    if task = socket.assigns[:task], do: Task.shutdown(task, :brutal_kill)

    with {%Task{} = quick, _from, _timer} <- socket.assigns[:quick],
         do: Task.shutdown(quick, :brutal_kill)

    if socket.assigns[:turn?] != nil, do: settle_turn(socket, {:ended, :closed})
    stop_interim(socket)
    :ok
  end

  # The quick lane has no answer, or none in time: the page is told to
  # ask for the unlock, and the work stops.
  defp quick_unlock(%{assigns: %{quick: {%Task{} = task, from, timer}}} = socket) do
    Process.cancel_timer(timer)
    Task.shutdown(task, :brutal_kill)
    reply(from, {:ok, %{lane: "unlock"}})
    assign(socket, quick: :asked)
  end

  defp quick_unlock(socket), do: socket

  # The model's answer to a quiet. The live text can only make the wait
  # longer: its last words may veto an end, and nothing in it brings one
  # nearer. With no answer the verdict is "unsure", the page's own wait.
  #
  # The text has to have the last words for that, so an answer that comes
  # before them is kept until the pass that hears them is done. Older text
  # is no help: "Remind me to" is what "Remind me to buy milk" was.
  defp turn(socket, asked, result) do
    probability =
      case result do
        {:ok, probability} -> probability
        _error -> nil
      end

    took = System.monotonic_time(:millisecond) - asked.at
    socket = assign(socket, unjudged: {asked, probability, took})

    if up_to_date?(socket, asked.heard) do
      judge(socket)
    else
      Process.send_after(self(), {:text_late, asked.seq}, max(@text_wait - took, 0))
      socket
    end
  end

  # Whether the live text has heard the audio up to `heard`, or there is no
  # pass to wait for.
  defp up_to_date?(%{assigns: assigns}, heard) do
    not assigns.interim? or (assigns.interim_task == nil and assigns.interim_from >= heard)
  end

  # New live text: the verdict that waits for it is given, or the next pass
  # is started, if this one began before the last words were said.
  defp text_came(socket) do
    case {socket.assigns.unjudged, socket.assigns.turn_task} do
      {{asked, _probability, _took}, _task} -> text_came(socket, asked)
      {nil, {_task, asked}} -> text_came(socket, asked)
      {nil, nil} -> socket
    end
  end

  defp text_came(socket, asked) do
    if up_to_date?(socket, asked.heard), do: judge(socket), else: interim(socket, :now)
  end

  defp veto?(%{assigns: %{interim_text: %{stable: stable, tentative: tentative}}}),
    do: Turn.veto?(stable <> " " <> tentative)

  # Gives the verdict that waits, if there is one.
  defp judge(%{assigns: %{unjudged: {asked, probability, took}}} = socket) do
    veto = veto?(socket)
    verdict = Turn.verdict(probability, veto)

    if Turn.acting?() do
      push(socket, "turn", %{
        seq: asked.seq,
        verdict: Atom.to_string(verdict),
        wait: Turn.wait_ms(verdict)
      })
    end

    assign(socket,
      unjudged: nil,
      turn: %{
        at: System.monotonic_time(:millisecond),
        at_ms: asked.at_ms,
        probability: probability,
        veto: veto,
        verdict: verdict,
        took_ms: took
      }
    )
  end

  defp judge(socket), do: socket

  # What followed a quiet is known: the verdict is logged with it, and a
  # question the model has not answered yet is dropped.
  defp settle_turn(socket, outcome) do
    case socket.assigns[:turn_task] do
      {task, _asked} -> Task.shutdown(task, :brutal_kill)
      nil -> :ok
    end

    if pending = socket.assigns[:turn], do: Turn.log(pending, outcome)
    assign(socket, turn_task: nil, turn: nil, unjudged: nil)
  end

  # The bytes of quiet at the end of the audio, from the page's count of
  # its milliseconds: a little less, so that the last word keeps its end,
  # a second at the most, and whole samples.
  defp quiet_bytes(ms, bytes) when is_integer(ms) and ms > @quiet_kept do
    quiet = div((min(ms, 1000) - @quiet_kept) * Dictation.bytes_per_second(), 1000)
    min(quiet - rem(quiet, 2), bytes)
  end

  defp quiet_bytes(_ms, _bytes), do: 0

  # What ended the dictation, of the page's causes, for the verdict's line.
  defp ended("pause"), do: :pause
  defp ended("assist_limit"), do: :limit
  defp ended(_why), do: :stopped

  # A live pass, when one is due: live text is on, the user has not
  # stopped, none is running, and enough new audio has come since the last.
  # `:now` asks for one however little audio is new.
  defp interim(%{assigns: assigns} = socket, due \\ :when_due) do
    least = if due == :now, do: 1, else: assigns.interim_every

    if assigns.interim? and not assigns.stopping and assigns.interim_task == nil and
         assigns.bytes - assigns.interim_from >= least do
      prompt = assigns.prompt || Vocabulary.prompt(assigns.context)

      from =
        min(round(Interim.offset(assigns.interim) * Dictation.sample_rate()) * 2, assigns.bytes)

      pcm = window(assigns.frames, assigns.bytes - from)
      seconds = assigns.bytes / Dictation.bytes_per_second()

      prompt_now =
        case Interim.context(assigns.interim) do
          "" -> prompt
          context -> prompt <> " " <> context
        end

      task =
        Task.Supervisor.async_nolink(Joseph.Dictation.TaskSupervisor, fn ->
          Dictation.interim(pcm, prompt_now)
        end)

      assign(socket, interim_task: {task, seconds}, interim_from: assigns.bytes, prompt: prompt)
    else
      socket
    end
  end

  # The last `size` bytes of the audio, from the frames, newest first.
  defp window(frames, size) do
    {taken, _count} =
      Enum.reduce_while(frames, {[], 0}, fn frame, {taken, count} ->
        if count >= size,
          do: {:halt, {taken, count}},
          else: {:cont, {[frame | taken], count + byte_size(frame)}}
      end)

    pcm = IO.iodata_to_binary(taken)
    binary_part(pcm, byte_size(pcm) - size, size)
  end

  defp show_interim(socket, interim) do
    text = Interim.text(interim)
    socket = assign(socket, interim: interim)

    if text == socket.assigns.interim_text do
      socket
    else
      seq = socket.assigns.interim_seq + 1
      push(socket, "interim", Map.put(text, :seq, seq))
      assign(socket, interim_seq: seq, interim_text: text)
    end
  end

  defp stop_interim(socket) do
    case socket.assigns[:interim_task] do
      {task, _seconds} -> Task.shutdown(task, :brutal_kill)
      nil -> :ok
    end

    assign(socket, interim_task: nil, stopping: true)
  end

  # At the longest a dictation may be: what has come is transcribed, and
  # nothing more is taken.
  defp at_limit(%{assigns: %{frames: []}} = socket), do: fail(socket, "too_long")

  defp at_limit(socket) do
    push(socket, "limit", %{})
    transcribe(socket)
  end

  defp transcribe(socket) do
    socket = stop_interim(socket)

    if Auth.active_device?(socket.assigns.device) do
      pcm = socket.assigns.frames |> Enum.reverse() |> IO.iodata_to_binary()
      context = socket.assigns.context

      task =
        Task.Supervisor.async_nolink(Joseph.Dictation.TaskSupervisor, fn ->
          Dictation.transcribe(pcm, context)
        end)

      {:noreply, assign(socket, frames: [], state: :transcribing, task: task)}
    else
      fail(socket, "unauthorised")
    end
  end

  # What ended the recording, as the page saw it: a cause such as
  # "release" or "track_ended" and the latest events on the button and the
  # page, each a name and the milliseconds since the dictation began. Only
  # names and numbers of a known shape are logged, never words, so that a
  # recording that stops by itself can be traced on the device it happens.
  defp log_stop(params, socket) do
    why = if trace_word?(params["why"]), do: params["why"], else: "?"

    trace =
      case params["trace"] do
        list when is_list(list) ->
          list
          |> Enum.take(-@trace_max)
          |> Enum.filter(&trace_entry?/1)
          |> Enum.join(" ")

        _ ->
          ""
      end

    seconds = Float.round(socket.assigns.bytes / Dictation.bytes_per_second(), 2)
    Logger.info("Dictation stopped by the page: why=#{why} audio=#{seconds}s trace=#{trace}")
  end

  defp trace_word?(word), do: is_binary(word) and Regex.match?(@trace_word, word)
  defp trace_entry?(entry), do: is_binary(entry) and Regex.match?(@trace_entry, entry)

  defp allowed(socket) do
    elapsed = System.monotonic_time(:millisecond) - socket.assigns.started
    div((elapsed + @slack_seconds * 1000) * Dictation.bytes_per_second(), 1000)
  end

  defp fail(socket, reason) do
    push(socket, "error", %{reason: to_string(reason)})
    {:stop, :normal, assign(socket, frames: [], state: :done)}
  end
end
