defmodule Joseph.Terminal do
  @moduledoc """
  The terminal of one session, shared by every client that attaches to it.

  The process is a tmux control-mode client (`tmux -C attach`) of the
  session's tmux session. It starts when the first client attaches and
  stops a little after the last one has gone; the agent's own process is
  not affected either way.

  A client that attaches gets a snapshot that rebuilds the screen as it is
  now, including recent scrollback and the modes a full-screen program has
  set (alternate screen, mouse reporting, bracketed paste), and then the
  pane's output as it arrives. Output goes to clients as raw bytes, the
  way the program wrote them.

  Copying. A program that takes the mouse, as Claude Code does, makes its
  own selection and copies it on the host, into a tmux paste buffer
  (`tmux load-buffer`). tmux tells its control-mode clients about every
  new buffer. Any program on the host can make one, at any time and in
  any session, so a buffer alone does not mean that the user has copied
  something. The process passes a buffer on only when a client has just
  selected something with the mouse in this terminal, by a drag or a
  double click: to that client, and once for each selection. tmux does
  not say which pane made a buffer, so one made in another session in
  that moment would pass too, and the process also checks that each line
  of the text, white space aside, is on this pane's screen. The page
  puts the text on the browser's clipboard. A buffer that comes without
  a selection, or with text the screen does not show, is left where it
  is.

  An OSC 52 sequence, which asks a terminal to set its clipboard, does
  nothing here. `set-clipboard external` has tmux ignore it, and the
  page's terminal does not act on it either. Nothing goes the other way:
  a program can read tmux's buffers, as any process on the host can, but
  never the browser's clipboard.

  Pasting. `paste/3` types text a client pasted, between the bracketed
  paste marks when the program in the pane has asked for them.

  The pane has one size, and every client shows it at that size. Any
  client may type and resize until one of them takes control; then only
  that client can, until it lets go or leaves. Control only means
  something while more than one client is attached, so the process lets
  it go when the clients come down to one, and tells them all how many
  are attached whenever that changes. Clients are counted by their IDs,
  so one client with two connections counts once.

  Messages to an attached process:

    * `{:terminal_output, session_id, bytes}`
    * `{:terminal_resized, session_id, cols, rows}`
    * `{:terminal_control, session_id, client_id | nil}`
    * `{:terminal_clients, session_id, count}` when the number of clients
      attached changes (the client that has just attached is not sent it)
    * `{:terminal_clipboard, session_id, text}` when a program has copied
      what this client selected
    * `{:terminal_clipboard_refused, session_id, :too_large}` when that was
      more than a client is sent
    * `{:terminal_closed, session_id}` when the tmux session has ended
  """

  use GenServer, restart: :temporary

  require Logger

  alias Joseph.Harness.Tmux
  alias Joseph.Sessions

  @registry Joseph.Terminal.Registry
  @supervisor Joseph.Terminal.Supervisor

  # How long the process stays after its last client has gone.
  @linger 30_000

  # Lines of scrollback sent with a snapshot.
  @scrollback 2_000

  # Characters of input in one send-keys command.
  @input_chunk 256

  # The most text, in bytes, that is passed on as one copy or taken as one
  # paste.
  @clipboard_limit 1_000_000

  # How long after a selection with the mouse a copy counts as made by it,
  # in milliseconds.
  @selection_window 2_000

  # Two clicks in one place within this many milliseconds are a double click.
  @double_click 500

  @formats ~w(pane_id pane_width pane_height alternate_on cursor_x cursor_y cursor_flag
              mouse_standard_flag mouse_button_flag mouse_any_flag mouse_all_flag mouse_sgr_flag
              bracket_paste_flag keypad_cursor_flag keypad_flag)

  ## Client API

  @doc """
  Attaches the calling process as `client_id`. Returns
  `{:ok, %{snapshot: bytes, cols: cols, rows: rows, controller: client_id | nil,
  clients: count}}`, where `clients` is the number of clients attached,
  this one included, or `{:error, :not_running}` when the session has no terminal.
  """
  def attach(session_id, client_id) do
    with {:ok, pid} <- ensure_started(session_id) do
      GenServer.call(pid, {:attach, client_id, self()}, 10_000)
    end
  catch
    :exit, _reason -> {:error, :not_running}
  end

  @doc "Types `data` into the terminal. `{:error, :locked}` when another client has control."
  def input(session_id, client_id, data) when is_binary(data),
    do: call(session_id, {:input, client_id, data})

  @doc """
  Pastes `text` into the terminal, on the same terms as `input/3`. It
  goes in as a bracketed paste when the program in the pane has asked for
  that. `{:error, :too_large}` for more than #{@clipboard_limit} bytes.
  """
  def paste(session_id, client_id, text) when is_binary(text),
    do: call(session_id, {:paste, client_id, text})

  @doc """
  The bytes that type `text` as a paste. Line ends become carriage
  returns, as a terminal sends them. A bracketed paste is wrapped in the
  marks, and an end mark inside the text is taken out, so that pasted text
  cannot end the paste early and have the rest read as typing.
  """
  def paste_frame(text, bracketed?) do
    text = String.replace(text, ["\r\n", "\n"], "\r")

    if bracketed?,
      do: "\e[200~" <> without_end_mark(text) <> "\e[201~",
      else: text
  end

  defp without_end_mark(text) do
    case String.replace(text, "\e[201~", "") do
      ^text -> text
      shorter -> without_end_mark(shorter)
    end
  end

  @doc "Sets the size of the pane, on the same terms as `input/3`."
  def resize(session_id, client_id, cols, rows) when is_integer(cols) and is_integer(rows),
    do: call(session_id, {:resize, client_id, cols, rows})

  @doc "Makes `client_id` the only client that can type and resize."
  def take_control(session_id, client_id), do: call(session_id, {:take_control, client_id})

  def release_control(session_id, client_id), do: call(session_id, {:release_control, client_id})

  defp call(session_id, message) do
    case Registry.lookup(@registry, session_id) do
      [{pid, _}] -> GenServer.call(pid, message)
      [] -> {:error, :not_running}
    end
  catch
    :exit, _reason -> {:error, :not_running}
  end

  defp ensure_started(session_id) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, session_id}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, _reason} -> {:error, :not_running}
    end
  end

  def start_link(session_id) do
    GenServer.start_link(__MODULE__, session_id, name: {:via, Registry, {@registry, session_id}})
  end

  ## Server

  @impl true
  def init(session_id) do
    Logger.metadata(session_id: session_id)

    with %Sessions.Session{} = session <- Sessions.get_session(session_id),
         true <- Tmux.alive?(session) do
      port =
        Port.open({:spawn_executable, Tmux.executable()}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: Tmux.control_args(session),
          # A client that finds no server starts one, which would keep
          # the server's variables for every session after.
          env: Joseph.ServerEnv.port()
        ])

      state = %{
        session_id: session_id,
        session: session,
        port: port,
        # The part of the stream after the last line break.
        partial: "",
        # The reply block being read, as {number, lines}, and the commands
        # whose replies have not arrived, oldest first.
        block: nil,
        waiting: :queue.new(),
        # The modes of the pane, between a description and its capture.
        described: nil,
        # Attached processes: pid => {client_id, monitor}.
        clients: %{},
        controller: nil,
        pane: nil,
        size: nil,
        linger: nil,
        # The mouse, for telling a selection from a click: where the button
        # went down, as {client_id, cell}, and the last click, as
        # {client_id, cell, time}.
        pressed: nil,
        clicked: nil,
        # The client that has just selected something, as {client_id, time},
        # until a copy has been passed on for it.
        selected: nil
      }

      # Server options, set here so that they do not depend on the tmux
      # configuration of the user the server runs as. The message log goes
      # off first: tmux runs a client's commands in order, so nothing typed
      # here is logged, even when no agent has started since the log came on.
      state =
        state
        |> command(Enum.join(Tmux.no_message_log(), " "), :message_log)
        |> command(Enum.join(Tmux.no_program_clipboard(), " "), :clipboard)

      {:ok, state}
    else
      _ -> {:stop, :not_running}
    end
  end

  @impl true
  def handle_call({:attach, client_id, pid}, from, state) do
    state = cancel_linger(state)

    # The modes and the screen are asked for in one line, which tmux runs
    # without reading anything from the program in between. Asked for one
    # after the other, they could be of different moments: a program that
    # changed screen or moved the cursor between the two left the client
    # with the text of one screen and the modes of the other. The
    # alternate screen has no scrollback of its own, and asking for some
    # there would give the ordinary screen's.
    #
    # tmux answers each command in the line with a block of its own: the
    # description, nothing for `if-shell` itself, then the capture. The
    # replies arrive in order, with no output between the capture and the
    # moment the client starts to receive output.
    line =
      "display-message -p '" <>
        Enum.map_join(@formats, " ", &"\#{#{&1}}") <>
        "' ; if-shell -F '\#{alternate_on}' 'capture-pane -p -e' " <>
        "'capture-pane -p -e -S -#{@scrollback}'"

    state =
      state
      |> command(line, {:describe, from, client_id, pid})
      |> expect(:ignore)
      |> expect({:capture, from, client_id, pid})

    {:noreply, state}
  end

  def handle_call({:input, client_id, data}, _from, state) do
    if may_drive?(state, client_id) and state.pane,
      do: {:reply, :ok, state |> watch_mouse(client_id, data) |> type(data)},
      else: {:reply, {:error, :locked}, state}
  end

  def handle_call({:paste, client_id, text}, _from, state) do
    cond do
      not may_drive?(state, client_id) or state.pane == nil ->
        {:reply, {:error, :locked}, state}

      byte_size(text) > @clipboard_limit ->
        {:reply, {:error, :too_large}, state}

      true ->
        # tmux is asked here and now, so that the paste keeps its place
        # among what is typed before and after it.
        {:reply, :ok, type(state, paste_frame(text, Tmux.bracketed_paste?(state.session)))}
    end
  end

  def handle_call({:resize, client_id, cols, rows}, _from, state) do
    cols = cols |> max(20) |> min(500)
    rows = rows |> max(5) |> min(200)

    cond do
      not may_drive?(state, client_id) ->
        {:reply, {:error, :locked}, state}

      state.size == {cols, rows} ->
        {:reply, :ok, state}

      true ->
        state = command(state, "refresh-client -C #{cols}x#{rows}", :ignore)
        notify(state, {:terminal_resized, state.session_id, cols, rows})
        {:reply, :ok, %{state | size: {cols, rows}}}
    end
  end

  def handle_call({:take_control, client_id}, _from, state),
    do: {:reply, :ok, set_controller(state, client_id)}

  def handle_call({:release_control, client_id}, _from, state) do
    if state.controller == client_id,
      do: {:reply, :ok, set_controller(state, nil)},
      else: {:reply, :ok, state}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    {lines, partial} = split_lines(state.partial <> data)
    state = Enum.reduce(lines, %{state | partial: partial}, &line/2)
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, _status}}, %{port: port} = state) do
    notify(state, {:terminal_closed, state.session_id})
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    case Map.pop(state.clients, pid) do
      {nil, _clients} ->
        {:noreply, state}

      {{client_id, _monitor}, clients} ->
        before = attached(state.clients)
        state = %{state | clients: clients}
        still_here? = Enum.any?(clients, fn {_pid, {id, _}} -> id == client_id end)
        count = attached(clients)

        if count != before, do: notify(state, {:terminal_clients, state.session_id, count})

        # A lock with nobody else to keep out is let go, so that the one
        # client left is back where it would be on its own.
        controller_gone? = state.controller == client_id and not still_here?

        state =
          if state.controller != nil and (controller_gone? or count <= 1),
            do: set_controller(state, nil),
            else: state

        {:noreply, maybe_linger(state)}
    end
  end

  def handle_info(:linger, %{clients: clients} = state) when clients == %{},
    do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  ## The control-mode stream

  defp line("%begin " <> rest, state) do
    [_time, number, flags] = String.split(rest, " ", parts: 3)
    %{state | block: {number, flags, []}}
  end

  defp line("%end " <> rest, %{block: {number, flags, lines}} = state) do
    if match?([_, ^number | _], String.split(rest, " ")),
      do: finish(%{state | block: nil}, flags, {:ok, Enum.reverse(lines)}),
      else: %{state | block: {number, flags, ["%end " <> rest | lines]}}
  end

  defp line("%error " <> rest, %{block: {number, flags, lines}} = state) do
    if match?([_, ^number | _], String.split(rest, " ")),
      do: finish(%{state | block: nil}, flags, {:error, Enum.reverse(lines)}),
      else: %{state | block: {number, flags, ["%error " <> rest | lines]}}
  end

  defp line(text, %{block: {number, flags, lines}} = state),
    do: %{state | block: {number, flags, [text | lines]}}

  defp line("%output " <> rest, state) do
    case String.split(rest, " ", parts: 2) do
      [_pane, data] -> notify(state, {:terminal_output, state.session_id, unescape(data)})
      _ -> :ok
    end

    state
  end

  defp line("%paste-buffer-changed " <> name, state), do: copied(state, String.trim(name))

  defp line(_notification, state), do: state

  # A block with flag 1 answers a command this client sent.
  defp finish(state, "1" <> _, result) do
    case :queue.out(state.waiting) do
      {{:value, waiting}, rest} -> answered(%{state | waiting: rest}, waiting, result)
      {:empty, _} -> state
    end
  end

  defp finish(state, _flags, _result), do: state

  defp answered(state, :ignore, _result), do: state

  defp answered(state, :message_log, result) do
    if match?({:error, _}, result) do
      Logger.warning(
        "tmux did not turn off its message log, so agents may be able to read what is typed in this terminal"
      )
    end

    state
  end

  defp answered(state, :clipboard, result) do
    if match?({:error, _}, result) do
      Logger.warning("tmux did not set set-clipboard, so programs may be able to set its buffers")
    end

    state
  end

  # The description is kept for the capture that follows it.
  defp answered(state, {:describe, _from, _client_id, _pid}, {:ok, [description | _]}) do
    case String.split(description, " ") do
      [pane | values] when length(values) == length(@formats) - 1 ->
        %{state | pane: pane, described: @formats |> tl() |> Enum.zip(values) |> Map.new()}

      _ ->
        %{state | described: nil}
    end
  end

  # When a command fails, tmux drops the rest of its line and answers
  # none of it, so the two replies that were to follow will not come.
  defp answered(state, {:describe, from, _client_id, _pid}, _error) do
    GenServer.reply(from, {:error, :not_running})
    %{state | described: nil, waiting: state.waiting |> :queue.drop() |> :queue.drop()}
  end

  defp answered(%{described: nil} = state, {:capture, from, _client_id, _pid}, _result) do
    GenServer.reply(from, {:error, :not_running})
    state
  end

  defp answered(%{described: modes} = state, {:capture, from, client_id, pid}, {:ok, lines}) do
    state = %{state | described: nil}
    cols = String.to_integer(modes["pane_width"])
    rows = String.to_integer(modes["pane_height"])
    monitor = Process.monitor(pid)
    before = attached(state.clients)
    clients = Map.put(state.clients, pid, {client_id, monitor})
    count = attached(clients)

    # The others hear of the new client; it learns the count from the reply.
    if count != before, do: notify(state, {:terminal_clients, state.session_id, count})

    GenServer.reply(
      from,
      {:ok,
       %{
         snapshot: snapshot(lines, modes),
         cols: cols,
         rows: rows,
         controller: state.controller,
         clients: count
       }}
    )

    %{state | clients: clients, size: {cols, rows}}
  end

  defp answered(state, {:capture, from, _client_id, _pid}, _error) do
    GenServer.reply(from, {:error, :not_running})
    %{state | described: nil}
  end

  defp command(state, text, waiting) do
    Port.command(state.port, text <> "\n")
    expect(state, waiting)
  end

  # One more reply to come, for a line that holds more than one command.
  defp expect(state, waiting), do: %{state | waiting: :queue.in(waiting, state.waiting)}

  defp type(state, data) do
    for keys <- send_keys(data), reduce: state do
      state -> command(state, "send-keys -t #{state.pane} " <> keys, :ignore)
    end
  end

  ## Copies

  # The page sends the mouse to the program as SGR reports. A selection is
  # the left button let go somewhere else than it went down, or let go
  # twice in one place.
  defp watch_mouse(state, client_id, data) do
    ~r/\e\[<(\d{1,3});(\d{1,4});(\d{1,4})([Mm])/
    |> Regex.scan(data, capture: :all_but_first)
    |> Enum.reduce(state, fn [code, x, y, kind], state ->
      # Shift, Alt and Ctrl add 4, 8 and 16; motion and the wheel add more.
      if Bitwise.band(String.to_integer(code), Bitwise.bnot(28)) == 0,
        do: left_button(state, client_id, {x, y}, kind),
        else: state
    end)
  end

  defp left_button(state, client_id, cell, "M"), do: %{state | pressed: {client_id, cell}}

  defp left_button(%{pressed: {client_id, from}} = state, client_id, cell, "m") do
    now = System.monotonic_time(:millisecond)

    double? =
      match?({^client_id, ^cell, at} when now - at <= @double_click, state.clicked)

    state = %{state | pressed: nil, clicked: {client_id, cell, now}}
    if from != cell or double?, do: %{state | selected: {client_id, now}}, else: state
  end

  defp left_button(state, _client_id, _cell, "m"), do: %{state | pressed: nil}

  # A paste buffer is new or has changed. The buffers Joseph makes itself
  # to type a message into a session (`Joseph.Harness.Tmux.submit/4`) are
  # not copies.
  defp copied(state, "joseph-" <> _), do: state
  defp copied(%{selected: nil} = state, _name), do: state

  defp copied(%{selected: {client_id, at}} = state, name) do
    with true <- System.monotonic_time(:millisecond) - at <= @selection_window,
         true <- name =~ ~r/\A[\w.-]+\z/,
         {:ok, text} when text != "" <- Tmux.buffer(name),
         true <- String.valid?(text) do
      message =
        cond do
          byte_size(text) > @clipboard_limit ->
            {:terminal_clipboard_refused, state.session_id, :too_large}

          on_screen?(state.pane, text) ->
            {:terminal_clipboard, state.session_id, text}

          true ->
            nil
        end

      # Text from elsewhere does not use up the selection, so the copy
      # that the selection makes still comes through after it.
      if message do
        for {pid, {^client_id, _monitor}} <- state.clients, do: send(pid, message)
        %{state | selected: nil}
      else
        state
      end
    else
      _ -> state
    end
  end

  # Whether each line of `text` is on the pane's screen, white space aside,
  # as a selection made there is. tmux's buffers belong to its whole
  # server, and a program in another session can make one at any time.
  # A program cannot draw on this pane from another session, so text
  # that is not on the screen did not come from what the user selected.
  defp on_screen?(pane, text) when is_binary(pane) do
    case Tmux.screen(pane) do
      {:ok, screen} ->
        screen = String.replace(screen, ~r/\s+/u, "")

        text
        |> String.split("\n")
        |> Enum.map(&String.replace(&1, ~r/\s+/u, ""))
        |> Enum.all?(&String.contains?(screen, &1))

      _ ->
        false
    end
  end

  defp on_screen?(_pane, _text), do: false

  ## Snapshots

  # The bytes that take a terminal that has just been reset to the state
  # of the pane.
  defp snapshot(lines, modes) do
    on? = &(modes[&1] == "1")
    row = String.to_integer(modes["cursor_y"]) + 1
    col = String.to_integer(modes["cursor_x"]) + 1

    [
      "\ec",
      if(on?.("alternate_on"), do: "\e[?1049h", else: ""),
      "\e[H\e[2J",
      Enum.intersperse(lines, "\r\n"),
      "\e[0m\e[#{row};#{col}H",
      if(on?.("cursor_flag"), do: "\e[?25h", else: "\e[?25l"),
      if(on?.("mouse_standard_flag"), do: "\e[?1000h", else: ""),
      if(on?.("mouse_button_flag"), do: "\e[?1002h", else: ""),
      if(on?.("mouse_any_flag") or on?.("mouse_all_flag"), do: "\e[?1003h", else: ""),
      if(on?.("mouse_sgr_flag"), do: "\e[?1006h", else: ""),
      if(on?.("bracket_paste_flag"), do: "\e[?2004h", else: ""),
      if(on?.("keypad_cursor_flag"), do: "\e[?1h", else: ""),
      if(on?.("keypad_flag"), do: "\e=", else: "")
    ]
    |> IO.iodata_to_binary()
  end

  ## Helpers

  # The number of clients attached, counted by ID.
  defp attached(clients) do
    clients |> Map.values() |> Enum.uniq_by(fn {id, _monitor} -> id end) |> length()
  end

  defp may_drive?(%{controller: nil}, _client_id), do: true
  defp may_drive?(%{controller: controller}, client_id), do: controller == client_id

  defp set_controller(state, client_id) do
    notify(state, {:terminal_control, state.session_id, client_id})
    %{state | controller: client_id}
  end

  defp notify(state, message) do
    for {pid, _client} <- state.clients, do: send(pid, message)
    :ok
  end

  defp maybe_linger(%{clients: clients} = state) when clients == %{} do
    %{state | linger: Process.send_after(self(), :linger, linger())}
  end

  defp maybe_linger(state), do: state

  defp cancel_linger(%{linger: nil} = state), do: state

  defp cancel_linger(%{linger: timer} = state) do
    Process.cancel_timer(timer)
    %{state | linger: nil}
  end

  defp linger, do: Application.get_env(:joseph, :terminal_linger, @linger)

  defp split_lines(data) do
    parts = String.split(data, "\n")
    {complete, [partial]} = Enum.split(parts, -1)
    {Enum.map(complete, &String.trim_trailing(&1, "\r")), partial}
  end

  # tmux writes a backslash and every byte below a space as a backslash
  # and three octal digits.
  defp unescape(data), do: unescape(data, [])

  defp unescape(<<?\\, a, b, c, rest::binary>>, acc)
       when a in ?0..?3 and b in ?0..?7 and c in ?0..?7,
       do: unescape(rest, [(a - ?0) * 64 + (b - ?0) * 8 + (c - ?0) | acc])

  defp unescape(<<byte, rest::binary>>, acc), do: unescape(rest, [byte | acc])
  defp unescape(<<>>, acc), do: acc |> Enum.reverse() |> :erlang.list_to_binary()

  # The arguments of the send-keys commands that type `data`. ASCII goes as
  # hex, which needs no quoting. `-H` takes ASCII only, so other characters
  # go as literal text; none of them means anything to tmux's parser.
  defp send_keys(data) do
    data
    |> String.codepoints()
    |> Enum.chunk_by(&(byte_size(&1) == 1))
    |> Enum.flat_map(&Enum.chunk_every(&1, @input_chunk))
    |> Enum.map(fn [first | _] = characters ->
      if byte_size(first) == 1 do
        "-H" <> Enum.map_join(characters, &(" " <> Base.encode16(&1)))
      else
        "-l '" <> Enum.join(characters) <> "'"
      end
    end)
  end
end
