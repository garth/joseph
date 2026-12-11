defmodule JosephWeb.DictationChannel do
  @moduledoc """
  One dictation: the page streams the microphone's audio here and gets
  the text back (`Joseph.Dictation`).

  The topic is `dictation:<id>`, with an ID the page chose for this
  dictation. Joining takes a token from `token/1`, which the page asks
  its LiveView for just before (the `dictation_token` event, answered by
  `JosephWeb.DictationHook`). The token names the device and lasts five
  minutes, and the device must still be logged in, so a revoked device
  cannot start a dictation. A device has one dictation at a time.

  Messages:

      page -> server  "audio"  binary: 4-byte frame number (big-endian,
                               from 0) and 16 kHz mono 16-bit PCM, about
                               100 ms; a frame number already seen is
                               ignored
      server -> page  "ack"    %{upto: n}, every ten frames
      page -> server  "stop"   %{"last" => n}, the last frame's number
      server -> page  "final"  %{text: text}
      page -> server  "cancel"
      server -> page  "error"  %{reason: reason}

  Reasons: `too_long`, `too_fast`, `bad_frame`, `frames_missing`,
  `unauthorised`, `engine_down`, `engine_failed`, `timeout`. After an
  error, a `final` or a `cancel` the channel closes.

  The audio is kept in this process's memory and dropped when it ends.
  Nothing here writes it to disk or logs the words.
  """

  use JosephWeb, :channel

  alias Joseph.{Auth, Dictation}

  @salt "dictation"
  @max_age 300
  @max_frame Dictation.bytes_per_second()
  # Frames may come faster than real time for a moment (after a stall in
  # the page, or a resend), but not by more than this many seconds.
  @slack_seconds 10
  @ack_every 10
  # How long the channel waits for the page to leave after the final text.
  @linger 30_000

  @doc "The token a page of `device_id` needs to start a dictation."
  def token(device_id), do: Phoenix.Token.sign(JosephWeb.Endpoint, @salt, device_id)

  @impl true
  def join("dictation:" <> id, %{"token" => token} = params, socket)
      when byte_size(id) in 1..64 and is_binary(token) do
    with {:ok, device} <-
           Phoenix.Token.verify(JosephWeb.Endpoint, @salt, token, max_age: @max_age),
         true <- Auth.active_device?(device),
         {:ok, _owner} <- Registry.register(Joseph.Dictation.Registry, device, id) do
      Process.send_after(self(), :too_long, :timer.seconds(Dictation.max_seconds() + 30))

      socket =
        assign(socket,
          device: device,
          context: context(params),
          frames: [],
          next: 0,
          bytes: 0,
          started: System.monotonic_time(:millisecond),
          state: :recording,
          task: nil
        )

      {:ok, %{sample_rate: Dictation.sample_rate(), max_seconds: Dictation.max_seconds()}, socket}
    else
      {:error, {:already_registered, _pid}} -> {:error, %{reason: "busy"}}
      _ -> {:error, %{reason: "unauthorised"}}
    end
  end

  def join(_topic, _params, _socket), do: {:error, %{reason: "unauthorised"}}

  # The task the user is looking at helps Whisper with its name.
  defp context(%{"session" => session}) when is_binary(session) do
    case Ecto.UUID.cast(session) do
      {:ok, id} -> %{session_id: id}
      :error -> %{}
    end
  end

  defp context(_params), do: %{}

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
        {:noreply, socket}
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

      not Auth.active_device?(socket.assigns.device) ->
        fail(socket, "unauthorised")

      true ->
        pcm = socket.assigns.frames |> Enum.reverse() |> IO.iodata_to_binary()
        context = socket.assigns.context

        task =
          Task.Supervisor.async_nolink(Joseph.Dictation.TaskSupervisor, fn ->
            Dictation.transcribe(pcm, context)
          end)

        {:reply, :ok, assign(socket, frames: [], state: :transcribing, task: task)}
    end
  end

  def handle_in("stop", _params, socket),
    do: {:reply, {:error, %{reason: "bad_request"}}, socket}

  def handle_in("cancel", _params, socket) do
    {:stop, :normal, :ok, assign(socket, frames: [], state: :done)}
  end

  def handle_in(_event, _params, socket), do: {:reply, {:error, %{reason: "bad_request"}}, socket}

  @impl true
  def handle_info({ref, result}, %{assigns: %{task: %Task{ref: ref}}} = socket) do
    Process.demonitor(ref, [:flush])
    socket = assign(socket, task: nil, state: :done)

    case result do
      {:ok, text} ->
        push(socket, "final", %{text: text})
        Process.send_after(self(), :linger, @linger)
        {:noreply, socket}

      {:error, reason} ->
        fail(socket, reason)
    end
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{assigns: %{task: %Task{ref: ref}}} = socket
      ),
      do: fail(socket, "engine_failed")

  def handle_info(:too_long, %{assigns: %{state: :recording}} = socket),
    do: fail(socket, "too_long")

  def handle_info(:linger, socket), do: {:stop, :normal, socket}
  def handle_info(_message, socket), do: {:noreply, socket}

  defp allowed(socket) do
    elapsed = System.monotonic_time(:millisecond) - socket.assigns.started
    div((elapsed + @slack_seconds * 1000) * Dictation.bytes_per_second(), 1000)
  end

  defp fail(socket, reason) do
    push(socket, "error", %{reason: to_string(reason)})
    {:stop, :normal, assign(socket, frames: [], state: :done)}
  end
end
