defmodule Joseph.Sessions.Server do
  @moduledoc """
  The process that owns one session.

  It is the only writer of the session's events, inputs and registry row, so
  event numbers never collide and the session handles one turn at a time.
  Each change is written in one transaction with the events that describe
  it, and the events are broadcast after the transaction commits.

  The process keeps nothing that the database does not also hold. After a
  crash or a server restart it starts again from the stored rows and
  carries on with the queue.

  A session whose `harness` names a registered adapter also has an agent.
  The server launches it, hands it each input and stops it when the
  session is cancelled, archived or finished. An input is marked as with
  the agent only after the adapter has taken it, and a failed adapter call
  leaves a `harness_error` event and a failed session behind it. A session
  without an adapter is driven by its callers alone.

  No accepted input is dropped in silence. A session that tries to
  complete while it has input the agent may not have read is refused, and
  the refusal carries that input to the agent. A session that fails or is
  cancelled with such input tells the session upstream of it which inputs
  were lost.

  A worker that stops without a report is not left to sit. A worker's turn
  is meant to end in `request_input`, `complete_task` or `fail_task`. When
  one ends in none of them and no input is waiting, the server first
  reminds the worker, once, to use the tools. If the next turn ends the
  same way, the session upstream is told, with the last thing the worker
  wrote, and the session is marked `stopped_without_report`. Each happens
  at most once for each message somebody other than the server sent the
  worker, so a worker that keeps stopping is neither reminded for ever nor
  able to flood the session upstream. The check waits a moment after the
  turn ends (`config :joseph, :unreported_stop_grace`, two seconds by
  default, `nil` to turn the whole thing off), because a reply typed in
  while the turn was ending starts the next turn at once.

  A turn that the harness says failed, as one that ends in an error from
  the model's API does, leaves the session idle and is reported upstream
  at once as `turn_failed`, with the error. Nothing is sent to the agent,
  since another turn may fail the same way, and the report is made once
  for each message somebody other than the server sent.

  An agent that the harness says is waiting at a prompt in its terminal,
  with no permission request open here for anyone to answer, is marked
  `blocked` and reported upstream with what the harness said and the end
  of the screen, once in a turn for each kind of prompt. A harness that
  sends no notification for a prompt can show one on its screen
  (`screen_waiting/1`): the regular check of a session in a turn asks it,
  and a prompt seen on two checks in a row is taken the same way.

  A session in a turn whose log and terminal have both been quiet for
  `config :joseph, :stall_after` (ten minutes by default, `nil` for never)
  is marked `stalled` and reported upstream, once in a turn. Only a
  harness that can say when its agent last wrote anything
  (`last_output/1`) is checked.

  A harness can ask whether its agent may do something
  (`{:request_permission, request}`). The caller is not answered until
  someone decides, the agent's turn ends or the request times out. The
  callers that are waiting are held by the process and not by the
  database, so after a restart any request still open in the log is marked
  as expired.
  """

  use GenServer, restart: :transient

  import Ecto.Query

  alias Joseph.Harness
  alias Joseph.Preferences
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Input, Session}
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  # Statuses in which the agent is waiting and the next input can be delivered.
  @ready ~w(idle waiting_input)

  @signals ~w(ready turn_started turn_ended turn_failed notification compacting compacted)

  def start_link(session_id) do
    GenServer.start_link(__MODULE__, session_id, name: via(session_id))
  end

  def via(session_id), do: {:via, Registry, {Joseph.Sessions.Registry, session_id}}

  @impl true
  def init(session_id) do
    case Repo.get(Session, session_id) do
      nil ->
        {:stop, {:shutdown, :not_found}}

      session ->
        state = %{
          session: session,
          next_seq: max_seq(Event, session_id) + 1,
          next_input_seq: max_seq(Input, session_id) + 1,
          pending: [],
          # Callers waiting for a permission decision, by request number.
          permissions: %{},
          # The input last written about as held back, with the reason.
          held: nil,
          # The number of the event that recorded the last change of status.
          status_seq: last_status_seq(session_id),
          # When the last event was written, for the check on a stall.
          # After a restart the count starts again.
          last_event_at: DateTime.utc_now(),
          # What the last check found the agent waiting at on its screen.
          screen_waiting: nil,
          # The compaction asked for and not yet over, or `nil`. See
          # `pending_compact/1`.
          compact: pending_compact(session_id),
          # The compaction the harness is in the middle of, as far as its
          # signals say: `{:request, seq}` for one that was asked for,
          # `:other` for one it began of its own accord, or `nil`.
          native: native_compact(session_id),
          # Whether a start of the compaction is already due.
          compact_due: false
        }

        schedule_agent_check()
        {:ok, state, {:continue, :recover}}
    end
  end

  @impl true
  def handle_continue(:recover, state), do: {:noreply, state |> recover() |> maybe_deliver()}

  @impl true
  def handle_call({:start, meta}, _from, state) do
    session = state.session

    cond do
      session.status != "queued" and not Session.closed?(session) ->
        reply({:ok, session}, state)

      session.status != "queued" ->
        reply({:error, {:invalid_transition, session.status, "starting"}}, state)

      Harness.fetch(session.harness) == :error ->
        reply({:error, {:unknown_harness, session.harness}}, state)

      true ->
        {_session, state} = transact(state, &change_status!(&1, "starting", meta))
        state = prepare_and_launch(state)
        reply({:ok, state.session}, state)
    end
  end

  def handle_call({:signal, event, data}, _from, state) do
    # The harness may have a signal of its own to put into the server's
    # terms, or one that means nothing now, and may name its own ID for
    # the session.
    case Harness.signal(state.session, event, data) do
      {:ok, event, data} -> state |> note_native_id(data) |> signal(event, data)
      :ignore -> reply(:ok, state)
    end
  end

  def handle_call({:request_permission, request}, from, state) do
    if Session.closed?(state.session) do
      reply({:error, {:closed, state.session.status}}, state)
    else
      {event, state} =
        transact(state, fn state ->
          {event, state} = insert_event!(state, %{type: "permission_requested", payload: request})

          if state.session.status == "running" do
            {_session, state} =
              change_status!(state, "waiting_input", %{reason: "permission_requested"})

            {event, state}
          else
            {event, state}
          end
        end)

      timer = Process.send_after(self(), {:permission_timeout, event.seq}, permission_timeout())
      {:noreply, put_in(state.permissions[event.seq], %{from: from, timer: timer})}
    end
  end

  def handle_call({:answer_permission, request, decision, meta}, _from, state) do
    if Map.has_key?(state.permissions, request) do
      event = %{
        type: "permission_answered",
        sender: meta[:sender] || "server",
        device: meta[:device],
        payload: Map.put(decision, :request, request)
      }

      # The turn carries on, so input that waited for the answer can go in.
      reply(:ok, state |> close_permission(request, event, {:ok, decision}) |> maybe_deliver())
    else
      reply({:error, :not_pending}, state)
    end
  end

  def handle_call({:compact, meta}, _from, state) do
    session = state.session

    cond do
      Session.closed?(session) ->
        reply({:error, {:closed, session.status}}, state)

      not Harness.compact?(session.harness) ->
        reply({:error, :not_supported}, state)

      # An agent launched before the hooks that say a compaction began and
      # ended would never say so, and would hold its input back until the
      # compaction timed out.
      Sessions.hooks_version(session.id) < Harness.hooks_version() ->
        reply({:error, :old_hooks}, state)

      state.compact != nil ->
        reply({:ok, if(state.compact.phase == :queued, do: :queued, else: :running)}, state)

      true ->
        instructions = meta[:instructions]

        {event, state} =
          transact(
            state,
            &insert_event!(&1, %{
              type: "compact_requested",
              sender: meta[:sender] || "server",
              device: meta[:device],
              payload: %{instructions: instructions, idempotency_key: meta[:idempotency_key]}
            })
          )

        state = %{state | compact: new_compact(event.seq, instructions)}

        # An agent that is free is asked at once, so the caller hears
        # whether the command could be typed. One in a turn is asked when
        # the turn ends.
        if free?(state) do
          case send_compact(state) do
            {:ok, state} -> reply({:ok, :running}, state)
            {:error, reason, state} -> reply({:error, {:harness, reason}}, maybe_deliver(state))
          end
        else
          reply({:ok, :queued}, state)
        end
    end
  end

  def handle_call(:pending_permissions, _from, state) do
    reply(state.permissions |> Map.keys() |> Enum.sort(), state)
  end

  def handle_call({:append_event, attrs}, _from, state) do
    changeset = Event.changeset(state.session.id, state.next_seq, attrs)

    if changeset.valid? do
      {event, state} = transact(state, &insert_event!(&1, attrs))
      reply({:ok, event}, state)
    else
      reply({:error, changeset}, state)
    end
  end

  def handle_call({:set_status, to, meta}, _from, state) do
    from = state.session.status

    cond do
      from == to ->
        reply({:ok, state.session}, state)

      to in ["cancelled", "archived"] or not Session.transition_allowed?(from, to) ->
        # Cancelling and archiving have their own calls because they do more
        # than change the status.
        reply({:error, {:invalid_transition, from, to}}, state)

      # A session does not complete while it has input the agent may not
      # have read. The caller gets those inputs back to show to the agent,
      # which is a delivery that needs nothing from the harness, so they
      # count as delivered and the next attempt goes through.
      to == "completed" and outstanding?(state) ->
        {inputs, state} = transact(state, &refuse_completion!(&1, meta))
        reply({:error, {:unread_input, inputs}}, state)

      true ->
        # A last look at what the agent ran with, before the session closes.
        state = if to in Session.closed_statuses(), do: note_in_use(state, %{}), else: state

        {{session, lost}, state} =
          transact(state, fn state ->
            {lost, state} = if to == "failed", do: lose_inputs!(state, to), else: {[], state}
            {session, state} = change_status!(state, to, meta)
            {{session, lost}, state}
          end)

        Joseph.Tasks.report_undelivered(session, lost, to)
        reply({:ok, session}, maybe_deliver(state))
    end
  end

  # Asks the harness once what the session's agent runs with, or ran with.
  def handle_call(:refresh_in_use, _from, state) do
    state = note_in_use(state, %{})
    reply({:ok, state.session}, state)
  end

  def handle_call({:set_pr_url, url, _meta}, _from, %{session: %{pr_url: url}} = state),
    do: reply({:ok, state.session}, state)

  def handle_call({:set_pr_url, url, meta}, _from, state) do
    {session, state} =
      transact(state, fn state ->
        session = state.session |> Ecto.Changeset.change(pr_url: url) |> Repo.update!()

        {_event, state} =
          insert_event!(%{state | session: session}, %{
            type: "pr_recorded",
            sender: meta[:sender] || "server",
            payload: %{pr_url: url}
          })

        {session, state}
      end)

    reply({:ok, session}, state)
  end

  def handle_call({:send_input, attrs}, _from, state) do
    session = state.session
    changeset = Input.changeset(session.id, state.next_input_seq, attrs)
    key = Ecto.Changeset.get_field(changeset, :idempotency_key)
    existing = key && Repo.get_by(Input, session_id: session.id, idempotency_key: key)

    cond do
      existing ->
        reply({:ok, existing}, state)

      Session.closed?(session) ->
        reply({:error, {:not_accepting_input, session.status}}, state)

      not changeset.valid? ->
        reply({:error, changeset}, state)

      true ->
        {input, state} = queue_input(state, changeset, attrs)

        # Read again, so the caller sees what became of the input: it may
        # have gone to the agent already.
        state = maybe_deliver(state)
        reply({:ok, Repo.get_by!(Input, session_id: input.session_id, seq: input.seq)}, state)
    end
  end

  def handle_call({:cancel_input, input_seq, meta}, _from, state) do
    case Repo.get_by(Input, session_id: state.session.id, seq: input_seq) do
      nil ->
        reply({:error, :not_found}, state)

      %Input{state: "cancelled"} = input ->
        reply({:ok, input}, state)

      %Input{state: "delivered"} ->
        reply({:error, :already_delivered}, state)

      # The agent has it in hand, whether or not it has read it.
      %Input{state: "sent"} ->
        reply({:error, :already_delivered}, state)

      %Input{state: "undelivered"} = input ->
        reply({:ok, input}, state)

      input ->
        {input, state} = transact(state, &cancel_input!(&1, input, meta))
        reply({:ok, input}, state)
    end
  end

  def handle_call({:cancel, meta}, _from, state) do
    status = state.session.status

    cond do
      status in ["cancelled", "archived"] ->
        reply({:ok, state.session}, state)

      not Session.transition_allowed?(status, "cancelled") ->
        reply({:error, {:invalid_transition, status, "cancelled"}}, state)

      true ->
        {{session, inputs}, state} =
          transact(state, fn state ->
            inputs = outstanding(state)

            state =
              Enum.reduce(inputs, state, fn input, state ->
                {_input, state} = cancel_input!(state, input, meta)
                state
              end)

            {session, state} = change_status!(state, "cancelled", meta)
            {{session, inputs}, state}
          end)

        # Whoever cancels knows what goes with it. Anyone else who had
        # input waiting is told.
        Joseph.Tasks.report_undelivered(session, inputs, "cancelled", meta[:sender])
        reply({:ok, session}, stop_harness(state))
    end
  end

  def handle_call({:archive, meta}, _from, state) do
    status = state.session.status

    cond do
      status == "archived" ->
        reply({:ok, state.session}, state)

      not Session.transition_allowed?(status, "archived") ->
        reply({:error, {:invalid_transition, status, "archived"}}, state)

      true ->
        {session, state} = transact(state, &change_status!(&1, "archived", meta))
        reply({:ok, session}, state |> stop_harness() |> clean_up())
    end
  end

  @impl true
  def handle_info({:permission_timeout, request}, state) do
    if Map.has_key?(state.permissions, request),
      do: {:noreply, state |> expire_permission(request, "timeout") |> maybe_deliver()},
      else: {:noreply, state}
  end

  # The moment allowed after a turn ended is over. If the session has not
  # moved since, the worker stopped without a report.
  def handle_info({:unreported_stop, status_seq, text}, state) do
    {:noreply, unreported_stop(state, status_seq, text)}
  end

  # An agent whose process has gone in the middle of a turn will never
  # report that the turn ended, so the session fails instead of waiting.
  def handle_info(:check_agent, state) do
    session = state.session
    launched? = session.status == "running" or session.native_session_id != nil

    state =
      with true <- session.status in ["starting", "running"] and launched?,
           {:ok, adapter} <- Harness.fetch(session.harness),
           :exited <- adapter.status(session) do
        harness_failed(state, :agent_exited)
      else
        _ -> state
      end

    state =
      state
      |> check_screen()
      |> check_stall()
      |> check_progress()
      |> relay_progress()
      |> check_in_use()
      |> check_compact()

    unless Session.closed?(state.session), do: schedule_agent_check()
    # Input the agent could not take a moment ago is tried again.
    {:noreply, maybe_deliver(state)}
  end

  # The agent's turn ended a moment ago, and a compaction waits for it.
  def handle_info({:compact_due, seq}, state) do
    state = %{state | compact_due: false}

    state =
      with %{seq: ^seq, phase: :queued} <- state.compact,
           true <- free?(state) do
        case send_compact(state) do
          {:ok, state} -> state
          {:error, _reason, state} -> state
        end
      else
        _ -> state
      end

    {:noreply, maybe_deliver(state)}
  end

  def handle_info({:workspace_prepared, workspace_id, result}, state) do
    {:noreply, workspace_prepared(state, workspace_id, result)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule_agent_check do
    if interval = Application.get_env(:joseph, :agent_check_interval, 5_000) do
      Process.send_after(self(), :check_agent, interval)
    end
  end

  # An archived session has nothing left to do, so its process stops.
  defp reply(reply, %{session: %Session{status: "archived"}} = state) do
    {:stop, :normal, reply, state}
  end

  defp reply(reply, state), do: {:reply, reply, state}

  # Delivers the oldest queued input if the agent is waiting for one. The
  # session goes to `running`, so the next input waits for this turn to end.
  # Nothing is delivered while a permission request is open: the agent is
  # in the middle of a turn, waiting for the decision.
  #
  # An agent in the middle of a turn gets the input too, if its harness can
  # take one then. Such an input is `sent`: the agent has it in hand, and
  # nothing says when it reads it.
  #
  # A compaction asked for comes before any input queued after it, so
  # nothing is delivered or typed in while one waits or runs. One that
  # waits is started once the agent is free.
  defp maybe_deliver(%{compact: %{phase: phase}} = state) do
    if phase == :queued and free?(state), do: compact_due(state), else: state
  end

  defp maybe_deliver(%{session: %Session{status: status}, permissions: permissions} = state)
       when status in @ready and permissions == %{} do
    case next_queued(state) do
      nil ->
        state

      input ->
        case hand_over(state, input) do
          :ok ->
            {_session, state} = transact(state, &deliver!(&1, input))
            # More can follow it, in a harness that takes input mid-turn.
            maybe_deliver(state)

          # The agent was launched again, with the hooks of this server.
          :resumed ->
            {_session, state} =
              transact(state, fn state ->
                {_event, state} =
                  insert_event!(state, %{
                    type: "harness_resumed",
                    payload: %{hooks: Harness.hooks_version()}
                  })

                deliver!(state, input)
              end)

            maybe_deliver(state)

          {:error, reason} ->
            harness_failed(state, reason)
        end
    end
  end

  defp maybe_deliver(%{session: %Session{status: "running"}, permissions: permissions} = state)
       when permissions == %{} do
    with %Input{} = input <- next_queued(state),
         {:ok, adapter} <- Harness.fetch(state.session.harness),
         true <- Harness.mid_turn_input?(adapter) do
      case adapter.interject(state.session, input.body) do
        :ok ->
          {_input, state} = transact(state, &mark_sent!(&1, input))
          maybe_deliver(%{state | held: nil})

        {:hold, reason} ->
          note_held(state, input, reason)

        {:error, reason} ->
          harness_failed(state, reason)
      end
    else
      _ -> state
    end
  end

  defp maybe_deliver(state), do: state

  defp next_queued(state), do: Repo.one(state.session.id |> queued_inputs() |> limit(1))

  defp queue_input(state, changeset, attrs) do
    transact(state, &queue_input!(&1, changeset, attrs))
  end

  defp queue_input!(state, changeset, attrs) do
    input = Repo.insert!(changeset)

    {_event, state} =
      insert_event!(state, %{
        type: "input_queued",
        sender: input.sender,
        device: input.device,
        chain_id: attrs[:chain_id],
        hop: attrs[:hop],
        # With the reaction the input is, if it is one, and with the text
        # as it was written and the files that came with it, when the body
        # differs from that text.
        payload:
          attrs
          |> reaction_payload(%{
            input_seq: input.seq,
            body: input.body,
            idempotency_key: input.idempotency_key
          })
          |> Joseph.Attachments.payload(attrs)
      })

    {input, %{state | next_input_seq: input.seq + 1}}
  end

  # An input that is the user's reaction to one of Joseph's messages says
  # so in its event (see `Joseph.Reactions`), which is how the conversation
  # tells it from a message the user typed.
  defp reaction_payload(%{reaction: %{} = reaction}, payload),
    do: Map.put(payload, :reaction, reaction)

  defp reaction_payload(_attrs, payload), do: payload

  # Writes down, once, that an input is waiting and why. The process
  # remembers which one it last wrote about, so the retries stay quiet.
  defp note_held(%{held: held} = state, input, reason) when held == {input.seq, reason},
    do: state

  defp note_held(state, input, reason) do
    {_event, state} =
      transact(
        state,
        &insert_event!(&1, %{
          type: "input_held",
          payload: %{input_seq: input.seq, reason: to_string(reason)}
        })
      )

    %{state | held: {input.seq, reason}}
  end

  # The agent was waiting and has been given the input, which starts a turn.
  defp deliver!(state, input) do
    {_input, state} = mark_delivered!(state, input, %{body: input.body})
    change_status!(state, "running", %{reason: "input_delivered"})
  end

  defp mark_delivered!(state, input, payload) do
    input = input |> Ecto.Changeset.change(state: "delivered") |> Repo.update!()

    {_event, state} =
      insert_event!(state, %{
        type: "input_delivered",
        sender: input.sender,
        device: input.device,
        payload: Map.put(payload, :input_seq, input.seq)
      })

    {input, state}
  end

  defp mark_sent!(state, input) do
    input = input |> Ecto.Changeset.change(state: "sent") |> Repo.update!()

    {_event, state} =
      insert_event!(state, %{
        type: "input_sent",
        sender: input.sender,
        device: input.device,
        payload: %{input_seq: input.seq, body: input.body}
      })

    {input, state}
  end

  # At the end of a turn, what was typed in during it has been read.
  defp settle_sent(state) do
    case inputs_in(state, ["sent"]) do
      [] ->
        state

      inputs ->
        {_inputs, state} =
          transact(state, fn state ->
            Enum.map_reduce(inputs, state, &mark_delivered!(&2, &1, %{reason: "turn_ended"}))
          end)

        state
    end
  end

  # Hands every input the agent may not have read back to the caller, and
  # counts it as delivered by that.
  defp refuse_completion!(state, meta) do
    {inputs, state} =
      Enum.map_reduce(outstanding(state), state, fn input, state ->
        mark_delivered!(state, input, %{body: input.body, reason: "completion_refused"})
      end)

    {_event, state} =
      insert_event!(state, %{
        type: "completion_refused",
        sender: meta[:sender] || "server",
        payload: %{reason: "unread_input", inputs: Enum.map(inputs, & &1.seq)}
      })

    {inputs, state}
  end

  # Marks the inputs the agent may not have read as `undelivered`, for a
  # session that is ending without them. Returns them as they were, so the
  # caller can say which had been sent and which had not.
  defp lose_inputs!(state, reason) do
    inputs = outstanding(state)

    state =
      Enum.reduce(inputs, state, fn input, state ->
        input |> Ecto.Changeset.change(state: "undelivered") |> Repo.update!()

        {_event, state} =
          insert_event!(state, %{
            type: "input_undelivered",
            sender: input.sender,
            device: input.device,
            payload: %{
              input_seq: input.seq,
              body: input.body,
              reason: reason,
              was: input.state,
              idempotency_key: input.idempotency_key
            }
          })

        state
      end)

    {inputs, state}
  end

  # A reminder to write a progress note is no message the agent has to
  # read before it may finish.
  defp outstanding(state),
    do: state |> inputs_in(Input.outstanding_states()) |> Enum.reject(&progress_reminder?/1)

  defp outstanding?(state), do: outstanding(state) != []

  defp inputs_in(state, states) do
    Repo.all(
      from i in Input,
        where: i.session_id == ^state.session.id and i.state in ^states,
        order_by: i.seq
    )
  end

  # Joseph is meant to speak to the user through `notify_user`,
  # and sometimes answers in its terminal without it. Nobody reads the
  # terminal, so when its turn ends with nothing said to the user, what it
  # wrote last is passed on in the same form. The harness gives that text
  # with the signal (Claude Code's `last_assistant_message`).
  defp relay_reply(%{session: %Session{kind: "coordinator"}} = state, %{} = data) do
    text = data["last_assistant_message"]

    if is_binary(text) and String.trim(text) != "" and not said_enough?(state) do
      tags = Joseph.Projects.tags(state.session, nil)

      {_event, state} =
        transact(
          state,
          &insert_event!(&1, %{
            type: "user_notified",
            sender: "session/" <> state.session.id,
            payload: %{
              message: text,
              source: "reply",
              projects: tags.projects,
              tasks: tags.tasks
            }
          })
        )

      state
    else
      state
    end
  end

  defp relay_reply(state, _data), do: state

  # What the server does with a signal, once the harness has put it in the
  # server's terms.
  defp signal(state, event, data) do
    # A turn boundary means the agent is no longer waiting at a permission
    # prompt, however that came about.
    state =
      if event in ["turn_started", "turn_ended", "turn_failed"],
        do: expire_permissions(state, event),
        else: state

    # Whatever was typed in during the turn has been read by its end: Claude
    # Code makes a message it has not taken up the start of its next turn. A
    # turn of Joseph's that failed is passed on the same way, and what
    # the harness wrote last is then the error.
    state =
      if event in ["turn_ended", "turn_failed"],
        do: state |> relay_reply(data) |> settle_sent() |> drop_progress_reminders(),
        else: state

    state = if event in @signals, do: note_in_use(state, data), else: state
    status = state.session.status

    cond do
      event not in @signals ->
        reply({:error, {:unknown_signal, event}}, state)

      event == "ready" and status == "starting" ->
        reply(:ok, signal_status(state, "idle", event))

      event == "turn_started" and status in @ready ->
        reply(:ok, signal_status(state, "running", event))

      event == "turn_ended" and status in ["starting", "running"] ->
        reply(:ok, state |> signal_status("idle", event) |> watch_unreported_stop(data))

      event == "turn_failed" and status in ["starting", "running"] ->
        reply(:ok, turn_failed(state, data))

      # The agent has finished its last turn, so its process can go.
      event in ["turn_ended", "turn_failed"] and Session.closed?(state.session) ->
        reply(:ok, stop_harness(state))

      event == "notification" ->
        reply(:ok, notified(state, data || %{}))

      event == "compacting" ->
        reply(:ok, compacting(state, data || %{}))

      event == "compacted" ->
        reply(:ok, compacted(state, data || %{}))

      true ->
        reply(:ok, state)
    end
  end

  # A harness that could not be told its own ID for the session at launch
  # reports it in a signal, and that is the one a resume needs.
  defp note_native_id(state, data) do
    session = state.session

    case Harness.native_session_id(session, data) do
      id when is_binary(id) and id != session.native_session_id ->
        {_event, state} =
          transact(state, fn state ->
            session = session |> Ecto.Changeset.change(native_session_id: id) |> Repo.update!()

            insert_event!(%{state | session: session}, %{
              type: "native_session_recorded",
              payload: %{native_session_id: id, was: state.session.native_session_id}
            })
          end)

        state

      _ ->
        state
    end
  end

  # Records the model and effort the harness says the agent is running
  # with, when a signal shows them and they are not what the row holds.
  defp note_in_use(state, %{} = data) do
    session = state.session

    changes =
      for {key, field} <- [model: :model_in_use, effort: :effort_in_use],
          value = Harness.in_use(session, data)[key],
          value != Map.fetch!(session, field),
          do: {field, value}

    if changes == [] do
      state
    else
      {_event, state} =
        transact(state, fn state ->
          session = state.session |> Ecto.Changeset.change(changes) |> Repo.update!()

          insert_event!(%{state | session: session}, %{
            type: "settings_in_use",
            payload: %{model: session.model_in_use, effort: session.effort_in_use}
          })
        end)

      state
    end
  end

  # A signal with nothing in it still lets the harness look for itself.
  defp note_in_use(state, nil), do: note_in_use(state, %{})
  defp note_in_use(state, _data), do: state

  # How often a turn is asked what it runs with once both are known.
  @in_use_interval :timer.seconds(30)

  # Asks the harness what the agent runs with while a turn is going, so
  # that it is known soon after the first reply and followed if it
  # changes. A worker that does its task in one turn completes before any
  # signal that ends a turn, so the signals alone would never show it.
  # Until both values are known every check asks; after that one in a
  # while does.
  defp check_in_use(%{session: %Session{status: status} = session} = state)
       when status in ["starting", "running"] and is_binary(session.native_session_id) do
    now = System.monotonic_time(:millisecond)
    known? = session.model_in_use != nil and session.effort_in_use != nil
    interval = Application.get_env(:joseph, :in_use_interval, @in_use_interval)
    asked_at = Map.get(state, :in_use_asked_at)

    if known? and asked_at != nil and now - asked_at < interval do
      state
    else
      state |> Map.put(:in_use_asked_at, now) |> note_in_use(%{})
    end
  end

  defp check_in_use(state), do: state

  # Whether there is nothing to pass on: the session has said something
  # to the user since its last input was delivered, or no input has been
  # delivered yet and the turn was its answer to the server's opening
  # message.
  #
  # A reaction to the user's message (`reacted_to_user`) is an answer too,
  # in a turn that began with something from the user. In a turn that
  # began with a task's report it is not, so that a reaction cannot stand
  # in for what the user should read about the task.
  defp said_enough?(state) do
    id = state.session.id

    # An input typed in during the turn counts from when it was typed.
    # The `input_delivered` written for it when the turn ends does not
    # count, and neither does one written when a completion is refused.
    turn_began =
      Repo.all(
        from e in Event,
          where: e.session_id == ^id and e.type in ["input_delivered", "input_sent"],
          order_by: [desc: e.seq],
          limit: 50,
          select: {e.seq, e.sender, e.payload}
      )
      |> Enum.find(fn {_seq, _sender, payload} -> payload["reason"] == nil end)

    case turn_began do
      nil ->
        true

      {seq, sender, _payload} ->
        answers =
          if sender == "user",
            do: ["user_notified", "reacted_to_user"],
            else: ["user_notified"]

        Repo.exists?(
          from e in Event,
            where: e.session_id == ^id and e.type in ^answers and e.seq > ^seq
        )
    end
  end

  ## Compaction
  #
  # The server alone follows a compaction, by the number of its
  # `compact_requested` event, which every later event about it names in
  # `request`. It goes `:queued` (waiting for the agent to be free), then
  # `:sent` (the command typed in), then `:running` (the harness's hook
  # said it began), and ends with `compacted` or `compact_failed`. While
  # one is under way nothing is delivered or typed in.

  # How long a compaction may take before it is given up on. Claude Code
  # takes a minute or two for a long conversation.
  @compact_timeout :timer.minutes(10)

  # How long after the command is typed the harness has to say it began
  # before the command is typed again, and how many times it is typed.
  # Codex shows its prompt while a turn is still ending and turns the
  # command down then, without a word to the server.
  @compact_confirm_after :timer.seconds(20)
  @compact_attempts 2

  # How long after a turn ends a compaction that waited for it starts.
  # Codex holds the turn open until its `Stop` hook, which is what tells
  # the server the turn ended, has its answer.
  @compact_delay 1_000

  defp new_compact(seq, instructions) do
    %{
      seq: seq,
      instructions: instructions,
      phase: :queued,
      # When the command was first typed, and last typed.
      sent_at: nil,
      last_sent_at: nil,
      attempts: 0,
      # The `status_changed` that the compaction made, so that it moves the
      # session back to `idle` only if nothing else has moved it since.
      status_seq: nil
    }
  end

  defp free?(state),
    do: state.session.status in @ready and state.permissions == %{}

  # The agent is free and a compaction waits for it. It is typed in a
  # moment later, from a message of its own, so that the signal that freed
  # the agent has had its answer first.
  defp compact_due(%{compact_due: true} = state), do: state

  defp compact_due(state) do
    delay = Application.get_env(:joseph, :compact_delay, @compact_delay)
    Process.send_after(self(), {:compact_due, state.compact.seq}, delay)
    %{state | compact_due: true}
  end

  # Types the command, after writing down that it is about to be typed:
  # a restart in between then finds the compaction `:sent`, and waits for
  # the harness or types it again, never twice at once. The first time,
  # the session goes to `running` for as long as the compaction lasts.
  defp send_compact(%{compact: compact} = state) do
    {{sent, status_seq}, state} =
      transact(state, fn state ->
        {status_seq, state} =
          if compact.status_seq == nil and state.session.status in @ready do
            {_session, state} = change_status!(state, "running", %{reason: "compact"})
            {state.status_seq, state}
          else
            {compact.status_seq, state}
          end

        {sent, state} =
          insert_event!(state, %{
            type: "compact_sent",
            payload: %{
              request: compact.seq,
              attempt: compact.attempts + 1,
              status_seq: status_seq
            }
          })

        {{sent, status_seq}, state}
      end)

    state = %{
      state
      | compact: %{
          compact
          | phase: if(compact.phase == :queued, do: :sent, else: compact.phase),
            sent_at: compact.sent_at || sent.inserted_at,
            last_sent_at: sent.inserted_at,
            attempts: compact.attempts + 1,
            status_seq: status_seq
        }
    }

    case Harness.compact(state.session, compact.instructions) do
      :ok ->
        {:ok, state}

      {:error, reason} ->
        {:error, reason, compact_failed(state, "harness_error", inspect(reason))}
    end
  end

  # The harness has begun to compact (its `PreCompact` hook). After the
  # command was typed, that is the compaction asked for, unless the
  # harness says it began of its own accord.
  defp compacting(%{compact: %{phase: :sent} = compact} = state, data) do
    if data["trigger"] == "auto" do
      %{state | native: :other}
    else
      {_event, state} =
        transact(
          state,
          &insert_event!(&1, %{
            type: "compact_started",
            payload: %{request: compact.seq, trigger: data["trigger"]}
          })
        )

      %{state | compact: %{compact | phase: :running}, native: {:request, compact.seq}}
    end
  end

  defp compacting(%{native: {:request, _seq}} = state, _data), do: state
  defp compacting(state, _data), do: %{state | native: :other}

  # The harness has compacted the conversation (its `PostCompact` hook):
  # the one asked for, one it did of its own accord (Claude Code does when
  # the context is nearly full) or that a person typed in the terminal, or
  # one that was given up on and has ended after all. Only the compaction
  # the harness said it began for a request ends that request; each is
  # written down, so the conversation can show where Joseph's memory was
  # summarised.
  defp compacted(state, data) do
    trigger = data["trigger"]

    case {state.native, state.compact} do
      {{:request, seq}, %{seq: seq}} ->
        finish_compact(state, trigger)

      # The hook that said it began was lost (the server was away), but
      # nothing else could have ended the command that was typed.
      {nil, %{phase: :sent}} when trigger != "auto" ->
        finish_compact(state, trigger)

      {{:request, seq}, _compact} ->
        {_event, state} =
          transact(
            state,
            &insert_event!(&1, %{
              type: "compacted",
              payload: %{trigger: trigger || "manual", request: seq, late: true}
            })
          )

        %{state | native: nil}

      _ ->
        {_event, state} =
          transact(
            state,
            &insert_event!(&1, %{type: "compacted", payload: %{trigger: trigger || "auto"}})
          )

        %{state | native: nil}
    end
  end

  defp finish_compact(%{compact: compact} = state, trigger) do
    {_session, state} =
      transact(state, fn state ->
        {_event, state} =
          insert_event!(state, %{
            type: "compacted",
            payload: %{trigger: trigger || "manual", request: compact.seq}
          })

        release_compact!(state, compact, "compacted")
      end)

    maybe_deliver(%{state | compact: nil, native: nil})
  end

  # Moves the session back to `idle`, if it is still in the `running`
  # that the compaction put it in.
  defp release_compact!(state, compact, reason) do
    if compact.status_seq != nil and state.status_seq == compact.status_seq and
         state.session.status == "running",
       do: change_status!(state, "idle", %{reason: reason}),
       else: {state.session, state}
  end

  # A compaction under way whose agent has gone, that the harness turned
  # down without a signal, or that has taken too long is given up on, and
  # the session is free again. One the harness has not said it began is
  # typed again, and given up on once it has been typed as often as it
  # may be.
  defp check_compact(%{compact: %{phase: phase} = compact} = state) when phase != :queued do
    now = DateTime.utc_now()
    timeout = Application.get_env(:joseph, :compact_timeout, @compact_timeout)
    confirm = Application.get_env(:joseph, :compact_confirm_after, @compact_confirm_after)

    cond do
      agent_exited?(state) ->
        compact_failed(state, "interrupted", nil)

      message = Harness.compact_failure(state.session, compact.sent_at) ->
        compact_failed(%{state | native: nil}, "refused", message)

      DateTime.diff(now, compact.sent_at, :millisecond) >= timeout ->
        compact_failed(state, "timeout", nil)

      phase == :sent and DateTime.diff(now, compact.last_sent_at, :millisecond) >= confirm ->
        if compact.attempts < @compact_attempts do
          case send_compact(state) do
            {:ok, state} -> state
            {:error, _reason, state} -> state
          end
        else
          compact_failed(state, "not_started", nil)
        end

      true ->
        state
    end
  end

  defp check_compact(state), do: state

  defp agent_exited?(state) do
    case Harness.fetch(state.session.harness) do
      {:ok, adapter} -> adapter.status(state.session) == :exited
      :error -> false
    end
  end

  # Gives up on the compaction under way. A compaction the harness had
  # begun and that has not ended may still end, so the next `compacted`
  # is put down to it and not to a later request; the event says so with
  # `open`.
  defp compact_failed(%{compact: compact} = state, reason, message) do
    open? = state.native == {:request, compact.seq}

    {_session, state} =
      transact(state, fn state ->
        {_event, state} =
          insert_event!(state, %{
            type: "compact_failed",
            payload: %{reason: reason, message: message, request: compact.seq, open: open?}
          })

        release_compact!(state, compact, "compact_failed")
      end)

    %{state | compact: nil}
  end

  # A compaction the log shows as asked for and not over, when the process
  # starts again.
  defp pending_compact(session_id) do
    case Sessions.compact_state(session_id) do
      nil ->
        nil

      %{request: requested, phase: phase, sent: sent} = found ->
        %{
          new_compact(requested.seq, requested.payload["instructions"])
          | phase: phase,
            sent_at: sent && sent.inserted_at,
            # The count for a retry starts again.
            last_sent_at: sent && DateTime.utc_now(),
            attempts: found.attempts,
            status_seq: found.status_seq
        }
    end
  end

  # The compaction the harness was in the middle of, from the log, when
  # the process starts again: one that was asked for and began, and has
  # not ended, whether or not it was given up on.
  defp native_compact(session_id) do
    Repo.one(
      from e in Event,
        where:
          e.session_id == ^session_id and
            e.type in ["compact_started", "compacted", "compact_failed"],
        order_by: [desc: e.seq],
        limit: 1
    )
    |> case do
      %Event{type: "compact_started", payload: %{"request" => seq}} ->
        {:request, seq}

      %Event{type: "compact_failed", payload: %{"open" => true, "request" => seq}} ->
        {:request, seq}

      _ ->
        nil
    end
  end

  # An agent that has gone ends any compaction asked of it: one under way
  # will not finish, and one that waits would be typed into nothing.
  defp drop_compact(%{compact: nil} = state), do: state

  defp drop_compact(state),
    do: compact_failed(%{state | native: nil}, "interrupted", nil)

  ## A worker that stops without a report

  @nudge """
  This message is from the Joseph server, not from the user and not from Joseph, the agent \
  that gave you your task. Your turn \
  ended, but you did not report through the joseph tools, so nobody has seen what you wrote: \
  nobody reads this terminal. Do one of these now:
  - If you asked a question or need a decision, call request_input with the whole question.
  - If the work is done, call complete_task, with the result itself in outcome: the answer, \
  figures, findings or links, not an account of what you did.
  - If you cannot finish, call fail_task with the reason.
  - If you stopped by mistake and there is more to do, carry on, and end with one of the above.
  You will not be reminded again. If this turn also ends without one of those calls, what \
  you wrote last is passed upstream as it is.\
  """

  # How much of a worker's last message goes into an event and a report.
  # The end is kept, since that is where a question usually is.
  @last_message_limit 4_000

  @doc "The message a worker gets when its turn ended without a report."
  def nudge, do: @nudge

  # A worker's turn has just ended and left it idle, so it neither asked
  # for input nor finished, and no input was waiting for it. The check is
  # put off for a moment: a reply that was typed in while the turn was
  # ending starts the next turn straight away, and that is no stop.
  defp watch_unreported_stop(%{session: %Session{kind: "worker", status: "idle"}} = state, data) do
    schedule_stop_check(state, Harness.last_message(state.session, data))
  end

  defp watch_unreported_stop(state, _data), do: state

  defp schedule_stop_check(state, text) do
    case Application.get_env(:joseph, :unreported_stop_grace, 2_000) do
      nil ->
        state

      0 ->
        unreported_stop(state, state.status_seq, text)

      grace ->
        Process.send_after(self(), {:unreported_stop, state.status_seq, text}, grace)
        state
    end
  end

  # Nothing has changed the status since the turn ended. The first stop
  # after a message from someone else gets the worker a reminder. The next
  # one is reported upstream. Any after that are only written down, until
  # someone sends the worker another message.
  defp unreported_stop(
         %{session: %Session{kind: "worker", status: "idle"}, status_seq: status_seq} = state,
         status_seq,
         text
       ) do
    text = clip(text)

    case stops_since_input(state) do
      [] ->
        state |> remind(text) |> maybe_deliver()

      stops ->
        if Enum.any?(stops, &(&1["action"] == "reported")),
          do: note_stop(state, text),
          else: report_stop(state, text, stops)
    end
  end

  defp unreported_stop(state, _status_seq, _text), do: state

  defp remind(state, text) do
    changeset =
      Input.changeset(state.session.id, state.next_input_seq, %{sender: "server", body: @nudge})

    {_input, state} =
      transact(state, fn state ->
        {_event, state} = insert_event!(state, stop_event("reminded", text))
        queue_input!(state, changeset, %{})
      end)

    state
  end

  defp report_stop(state, text, stops) do
    earlier =
      stops
      |> Enum.map(& &1["last_message"])
      |> Enum.reject(&(&1 in [nil, text]))
      |> List.last()

    times = count_events(state, "stopped_without_report", "reported") + 1

    {event, state} =
      transact(state, fn state ->
        state = set_attention!(state, "stopped_without_report")
        insert_event!(state, stop_event("reported", text))
      end)

    Joseph.Tasks.report_stopped(
      state.session,
      %{last_message: text, earlier_message: earlier, times: times},
      event.seq
    )

    state
  end

  defp note_stop(state, text) do
    {_event, state} =
      transact(state, fn state ->
        state = set_attention!(state, "stopped_without_report")
        insert_event!(state, stop_event("noted", text))
      end)

    state
  end

  defp stop_event(action, text) do
    %{type: "stopped_without_report", payload: %{action: action, last_message: text}}
  end

  # The `stopped_without_report` events written since the worker last got
  # a message from someone other than the server, oldest first.
  defp stops_since_input(state), do: since_input(state, "stopped_without_report")

  ## A turn that failed

  # The harness says the turn ended in an error, such as one from the
  # model's API. The agent wrote no report and cannot be asked for one: a
  # reminder would only start another turn that may fail the same way. So
  # the session goes idle and the session upstream is told at once, with
  # the error. As with a stop without a report, that happens once for each
  # message someone other than the server sent, and later failures are
  # only written down.
  defp turn_failed(state, data) do
    failure = Harness.turn_failure(state.session, data || %{})
    earlier = since_input(state, "turn_failed")
    report? = not Enum.any?(earlier, &(&1["action"] == "reported"))
    times = count_events(state, "turn_failed", "reported") + 1

    payload = %{
      action: if(report?, do: "reported", else: "noted"),
      error: failure.error,
      message: clip(failure.message)
    }

    {event, state} =
      transact(state, fn state ->
        {_session, state} = change_status!(state, "idle", %{reason: "turn_failed"})
        state = set_attention!(state, "turn_failed")
        insert_event!(state, %{type: "turn_failed", payload: payload})
      end)

    if report? do
      Joseph.Tasks.report_turn_failed(
        state.session,
        payload |> Map.delete(:action) |> Map.put(:times, times),
        event.seq
      )
    end

    maybe_deliver(state)
  end

  ## An agent waiting at a prompt in its terminal

  # Every notification from the harness is written down. One that says the
  # agent is waiting in its terminal for a person, while the session is in
  # a turn and no permission request is open here for someone to answer,
  # is a prompt nobody will see: the session is marked `blocked` and the
  # session upstream is told, with what the harness said and the end of
  # the screen. That happens once in a turn for each kind of prompt.
  defp notified(state, data) do
    {_event, state} =
      transact(state, &insert_event!(&1, %{type: "harness_notification", payload: data}))

    with %Session{status: status} when status in ["starting", "running"] <- state.session,
         true <- state.permissions == %{},
         %{kind: kind} = waiting <- Harness.waiting_at(state.session, data),
         false <- blocked_this_turn?(state, kind) do
      blocked(state, waiting)
    else
      _ -> state
    end
  end

  # A harness that has no notification for a prompt may show it on the
  # screen. What it shows is taken as a prompt once two checks in a row
  # have found the same one, so a dialog that is answered or goes away of
  # itself at once is passed over.
  defp check_screen(%{session: %Session{status: status}} = state)
       when status in ["starting", "running"] do
    waiting = if state.permissions == %{}, do: Harness.screen_waiting(state.session)
    seen = state.screen_waiting
    state = %{state | screen_waiting: waiting}

    with %{kind: kind} <- waiting,
         ^waiting <- seen,
         false <- blocked_this_turn?(state, kind) do
      blocked(state, waiting)
    else
      _ -> state
    end
  end

  defp check_screen(state), do: %{state | screen_waiting: nil}

  defp blocked_this_turn?(state, kind) do
    Repo.all(
      from e in Event,
        where:
          e.session_id == ^state.session.id and e.type == "blocked" and
            e.seq > ^(state.status_seq || 0),
        select: e.payload
    )
    |> Enum.any?(&(&1["kind"] == kind))
  end

  defp blocked(state, waiting) do
    payload = %{
      kind: waiting.kind,
      message: waiting.message,
      screen: clip(Harness.screen_tail(state.session))
    }

    {event, state} =
      transact(state, fn state ->
        state = set_attention!(state, "blocked")
        insert_event!(state, %{type: "blocked", payload: payload})
      end)

    Joseph.Tasks.report_blocked(state.session, payload, event.seq)
    state
  end

  # The payloads of the events of `type` written since the session last
  # got a message from someone other than the server, oldest first.
  defp since_input(state, type) do
    id = state.session.id

    # An `input_delivered` written at the end of a turn repeats an
    # `input_sent`, so it is no new message.
    began =
      Repo.all(
        from e in Event,
          where:
            e.session_id == ^id and e.type in ["input_delivered", "input_sent"] and
              e.sender != "server",
          order_by: [desc: e.seq],
          limit: 50,
          select: {e.seq, e.payload}
      )
      |> Enum.find_value(0, fn {seq, payload} ->
        if payload["reason"] != "turn_ended", do: seq
      end)

    Repo.all(
      from e in Event,
        where: e.session_id == ^id and e.type == ^type and e.seq > ^began,
        order_by: e.seq,
        select: e.payload
    )
  end

  defp count_events(state, type, action) do
    Repo.all(
      from e in Event,
        where: e.session_id == ^state.session.id and e.type == ^type,
        select: e.payload
    )
    |> Enum.count(&(&1["action"] == action))
  end

  defp clip(text) when is_binary(text) do
    if String.length(text) > @last_message_limit,
      do: "[…] " <> String.slice(text, -@last_message_limit, @last_message_limit),
      else: text
  end

  defp clip(_text), do: nil

  defp set_attention!(%{session: %Session{attention: attention}} = state, attention), do: state

  defp set_attention!(state, attention) do
    session = state.session |> Ecto.Changeset.change(attention: attention) |> Repo.update!()
    %{state | session: session}
  end

  ## A session in a turn that shows no sign of life

  # The agent's process is there, but a turn can still be stuck: at a
  # prompt nothing answers, on a message that was typed in and never
  # submitted, or after an error the harness reports no end of turn for.
  # The log is looked at first, so the harness is only asked once that has
  # been quiet for the whole time.
  defp check_stall(%{session: %Session{status: status} = session} = state)
       when status in ["starting", "running"] do
    with limit when is_integer(limit) <-
           Application.get_env(:joseph, :stall_after, :timer.minutes(10)),
         true <- quiet_ms(state.last_event_at) >= limit,
         %DateTime{} = output <- Harness.last_output(session) do
      cond do
        quiet_ms(output) >= limit and session.attention != "stalled" -> stalled(state, output)
        quiet_ms(output) < limit and session.attention == "stalled" -> stall_over(state)
        true -> state
      end
    else
      _ -> state
    end
  end

  defp check_stall(state), do: state

  defp quiet_ms(%DateTime{} = since), do: DateTime.diff(DateTime.utc_now(), since, :millisecond)

  # Upstream is told once in a turn, however often the terminal goes
  # quiet and comes back.
  defp stalled(state, output) do
    quiet_since = Enum.max([output, state.last_event_at], DateTime)

    report? =
      not Repo.exists?(
        from e in Event,
          where:
            e.session_id == ^state.session.id and e.type == "stalled" and
              e.seq > ^(state.status_seq || 0)
      )

    payload = %{
      quiet_since: quiet_since,
      quiet_minutes: div(quiet_ms(quiet_since), 60_000),
      reported: report?,
      # The end of the screen, which shows a prompt if it is stuck at one.
      screen: if(report?, do: clip(Harness.screen_tail(state.session)))
    }

    {event, quiet} =
      transact(state, fn state ->
        state = set_attention!(state, "stalled")
        insert_event!(state, %{type: "stalled", payload: payload})
      end)

    if report?,
      do: Joseph.Tasks.report_stalled(quiet.session, Map.delete(payload, :reported), event.seq)

    # These events are the server's own, and do not make the session any
    # less quiet.
    %{quiet | last_event_at: state.last_event_at}
  end

  defp stall_over(state) do
    {_event, active} =
      transact(state, fn state ->
        state = set_attention!(state, nil)
        insert_event!(state, %{type: "stall_over", payload: %{}})
      end)

    %{active | last_event_at: state.last_event_at}
  end

  ## A long turn with no progress note

  # A worker that is busy in a long turn and has written no progress note
  # leaves the user with no news of it. That is not a stall: the terminal
  # keeps moving. The spell without news counts from the latest of the
  # start of the turn, the last note, the last reminder, the last report
  # of no progress and the end of the last stall. After
  # `:progress_reminder_after` of it the worker is sent one short
  # reminder, typed in during the turn as any message is, which does not
  # end the turn. A spell that began with a reminder and has gone on for
  # `:no_progress_report_after` is reported upstream as `task_no_progress`,
  # at most once in `:no_progress_report_every`.
  #
  # The rule that keeps this apart from a stall: it only runs while the
  # session has no `attention`, so never while it is marked stalled or
  # blocked; a spell with a `stalled` event in it is passed over; and the
  # session must have shown a sign of life (an event, or output in its
  # terminal) within `stall_after`. A quiet task is the stall check's.

  @progress_nudge """
  This message is from the Joseph server, not from the user and not from Joseph. Your task \
  has been working for a while with no progress note. Call report_progress now with one or \
  two sentences on where the work stands, then carry on where you were. This needs no other \
  answer and does not end your task.\
  """

  @doc "The message a worker gets when it has worked long with no progress note."
  def progress_nudge, do: @progress_nudge

  @reminder_key "progress_reminder:"

  defp progress_reminder?(%Input{sender: "server", idempotency_key: @reminder_key <> _}),
    do: true

  defp progress_reminder?(_input), do: false

  @spell_events ~w(progress progress_reminded no_progress stalled stall_over)

  defp check_progress(
         %{
           session: %Session{kind: "worker", status: "running", attention: nil},
           permissions: permissions
         } = state
       )
       when permissions == %{} do
    with remind_after when is_integer(remind_after) <-
           Application.get_env(:joseph, :progress_reminder_after, :timer.minutes(15)),
         %{} = spell <- progress_spell(state) do
      report_after =
        Application.get_env(:joseph, :no_progress_report_after, :timer.minutes(15))

      cond do
        spell.stalled? ->
          state

        spell.start.type == "progress_reminded" and is_integer(report_after) and
          quiet_ms(spell.start.inserted_at) >= report_after and
          no_progress_report_due?(state) and busy?(state) ->
          no_progress(state, spell)

        quiet_ms(spell.since) >= remind_after and busy?(state) ->
          remind_progress(state, spell)

        true ->
          state
      end
    else
      _ -> state
    end
  end

  defp check_progress(state), do: state

  # The events of this turn that start or end a spell without news, and
  # where the current spell began.
  defp progress_spell(state) do
    turn = state.status_seq || 0

    events =
      Repo.all(
        from e in Event,
          where:
            e.session_id == ^state.session.id and e.seq >= ^turn and
              (e.seq == ^turn or e.type in @spell_events),
          order_by: e.seq
      )

    case events do
      [%Event{seq: ^turn} | _] ->
        start =
          events
          |> Enum.filter(&(&1.seq == turn or &1.type != "stalled"))
          |> List.last()

        %{
          start: start,
          since: start.inserted_at,
          stalled?: Enum.any?(events, &(&1.type == "stalled" and &1.seq > start.seq)),
          last_note: events |> Enum.filter(&(&1.type == "progress")) |> List.last()
        }

      _ ->
        nil
    end
  end

  # Whether the session has shown a sign of life recently enough that it
  # is not the stall check's business.
  defp busy?(state) do
    limit = Application.get_env(:joseph, :stall_after) || :timer.minutes(10)

    [state.last_event_at, Harness.last_output(state.session)]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
    |> case do
      nil -> false
      at -> quiet_ms(at) < limit
    end
  end

  defp no_progress_report_due?(state) do
    every = Application.get_env(:joseph, :no_progress_report_every, :timer.minutes(60))

    last =
      Repo.one(
        from e in Event,
          where: e.session_id == ^state.session.id and e.type == "no_progress",
          order_by: [desc: e.seq],
          limit: 1,
          select: e.inserted_at
      )

    last == nil or (is_integer(every) and quiet_ms(last) >= every)
  end

  # A harness that cannot take a message in the middle of a turn is not
  # given one: it would wait for the end of the turn and start another.
  # The reminder is then only written down, and the report follows it as
  # if it had been sent.
  defp remind_progress(state, spell) do
    quiet_since = progress_quiet_since(spell)

    mid_turn? =
      case Harness.fetch(state.session.harness) do
        {:ok, adapter} -> Harness.mid_turn_input?(adapter)
        :error -> false
      end

    payload = %{
      quiet_since: quiet_since,
      minutes: div(quiet_ms(quiet_since), 60_000),
      sent: mid_turn?
    }

    {_result, reminded} =
      transact(state, fn state ->
        {event, state} = insert_event!(state, %{type: "progress_reminded", payload: payload})

        if mid_turn? do
          changeset =
            Input.changeset(state.session.id, state.next_input_seq, %{
              sender: "server",
              body: @progress_nudge,
              idempotency_key: @reminder_key <> "#{state.session.id}:#{event.seq}"
            })

          queue_input!(state, changeset, %{})
        else
          {nil, state}
        end
      end)

    reminded = maybe_deliver(reminded)
    # These are the server's own, and are no sign that the agent is busy.
    %{reminded | last_event_at: state.last_event_at}
  end

  defp no_progress(state, spell) do
    if Preferences.progress(state.session) == "off" do
      state
    else
      quiet_since = progress_quiet_since(spell)

      payload = %{
        quiet_since: quiet_since,
        minutes: div(quiet_ms(quiet_since), 60_000),
        reminded_at: spell.start.inserted_at,
        last_note: spell.last_note && spell.last_note.payload["message"]
      }

      {_event, reported} =
        transact(state, fn state ->
          insert_event!(state, %{
            type: "no_progress",
            payload: Map.put(payload, :reminder_seq, spell.start.seq)
          })
        end)

      Joseph.Tasks.report_no_progress(reported.session, payload, spell.start.seq)
      %{reported | last_event_at: state.last_event_at}
    end
  end

  # When the task was last heard of: its last note in this turn, or the
  # start of the turn.
  defp progress_quiet_since(%{last_note: %Event{inserted_at: at}}), do: at

  defp progress_quiet_since(spell) do
    if spell.start.type == "status_changed", do: spell.start.inserted_at, else: spell.since
  end

  # At the end of a turn the agent no longer needs a reminder that is
  # still waiting to be typed in; delivered then, it would start a turn.
  defp drop_progress_reminders(state) do
    case state |> inputs_in(["queued"]) |> Enum.filter(&progress_reminder?/1) do
      [] ->
        state

      inputs ->
        {_inputs, state} =
          transact(state, fn state ->
            Enum.map_reduce(inputs, state, &cancel_input!(&2, &1, %{reason: "turn_ended"}))
          end)

        state
    end
  end

  # Under the progress level `all`, routine notes are passed upstream in
  # batches: whatever has come since the last batch, at most once in
  # `:progress_batch_every`, so that they never cost a turn each. An
  # important note has gone up already, by itself.
  @batch_limit 10

  defp relay_progress(%{session: %Session{kind: "worker"} = session} = state) do
    with false <- Session.closed?(session),
         every when is_integer(every) <-
           Application.get_env(:joseph, :progress_batch_every, :timer.minutes(5)),
         last = last_relayed(state),
         true <- last == nil or quiet_ms(last.inserted_at) >= every,
         [_ | _] = notes <- routine_notes(state, last),
         "all" <- Preferences.progress(session) do
      batch = Enum.take(notes, -@batch_limit)
      up_to = List.last(batch).seq

      {_event, state} =
        transact(state, fn state ->
          insert_event!(state, %{
            type: "progress_relayed",
            payload: %{
              up_to: up_to,
              notes: length(batch),
              left_out: length(notes) - length(batch)
            }
          })
        end)

      Joseph.Tasks.report_progress_batch(
        state.session,
        Enum.map(batch, &%{message: &1.payload["message"], at: &1.inserted_at}),
        up_to
      )

      state
    else
      _ -> state
    end
  end

  defp relay_progress(state), do: state

  defp last_relayed(state) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^state.session.id and e.type == "progress_relayed",
        order_by: [desc: e.seq],
        limit: 1
    )
  end

  defp routine_notes(state, last) do
    after_seq = (last && last.payload["up_to"]) || 0

    Repo.all(
      from e in Event,
        where: e.session_id == ^state.session.id and e.type == "progress" and e.seq > ^after_seq,
        order_by: e.seq
    )
    |> Enum.reject(&(&1.payload["important"] == true))
  end

  ## Harness

  # A workspace on a repository's direct lane is brought up to date with
  # the remote before the agent starts in it. That talks to the network,
  # so it runs in a process of its own while the session stays `starting`,
  # and the answer comes back as a `:workspace_prepared` message. Any
  # other session is launched at once.
  defp prepare_and_launch(state) do
    workspace = Workspaces.get(state.session.workspace_id)

    if Workspaces.needs_preparing?(workspace) do
      server = self()

      Task.start(fn ->
        result =
          try do
            Workspaces.prepare(workspace)
          rescue
            error -> {:error, Exception.message(error)}
          end

        send(server, {:workspace_prepared, workspace.id, result})
      end)

      state
    else
      launch(state)
    end
  end

  defp workspace_prepared(
         %{session: %Session{status: "starting", native_session_id: nil}} = state,
         workspace_id,
         result
       ) do
    workspace = Workspaces.get(workspace_id)

    with {:ok, branch} <- result,
         {:ok, workspace} <- Workspaces.set_branch(workspace, branch) do
      {_event, state} =
        transact(
          state,
          &insert_event!(&1, %{
            type: "workspace_prepared",
            payload: %{workspace_id: workspace.id, path: workspace.path, branch: branch}
          })
        )

      launch(state)
    else
      {:error, reason} -> workspace_failed(state, reason)
    end
  end

  # The session was cancelled, or launched some other way, in the meantime.
  defp workspace_prepared(state, _workspace_id, _result), do: state

  # The workspace could not be made ready, so the agent is never started.
  # The session upstream is told why in words it can pass on.
  defp workspace_failed(state, reason) do
    text = Workspaces.explain(reason) || inspect(reason)

    {lost, state} =
      transact(state, fn state ->
        {_event, state} =
          insert_event!(state, %{type: "workspace_not_ready", payload: %{reason: text}})

        {lost, state} = lose_inputs!(state, "failed")
        {_session, state} = change_status!(state, "failed", %{reason: "workspace_not_ready"})
        {lost, state}
      end)

    Joseph.Tasks.report_failure(state.session, text)
    Joseph.Tasks.report_undelivered(state.session, lost, "failed")
    state
  end

  # Starts the agent. The oldest queued input, if there is one, goes with
  # it as the brief; otherwise the session stays `starting` until the
  # harness signals that it is ready.
  defp launch(state) do
    {:ok, adapter} = Harness.fetch(state.session.harness)
    brief = Repo.one(state.session.id |> queued_inputs() |> limit(1))

    # With no brief, a session may have something to be told first.
    prompt = (brief && brief.body) || Harness.opening(state.session)

    case adapter.start(state.session, prompt, Harness.context(state.session)) do
      {:ok, native_id} ->
        {_result, state} =
          transact(state, fn state ->
            session =
              state.session
              |> Ecto.Changeset.change(native_session_id: native_id)
              |> Repo.update!()

            {event, state} =
              insert_event!(%{state | session: session}, %{
                type: "harness_started",
                payload: %{
                  harness: session.harness,
                  model: session.model,
                  effort: session.effort,
                  native_session_id: native_id,
                  hooks: Harness.hooks_version()
                }
              })

            if brief, do: deliver!(state, brief), else: {event, state}
          end)

        state

      {:error, reason} ->
        harness_failed(state, reason)
    end
  end

  # Gives an input to an agent that is waiting for one. An agent whose
  # process has gone is resumed with the input as its next message. The
  # input is marked as delivered only after this has worked, so one the
  # agent never got is not recorded as if it had. A session without an
  # adapter is driven by its callers, who read the input from the log.
  # `:resumed` says the agent was launched again.
  defp hand_over(state, input) do
    session = state.session

    case Harness.fetch(session.harness) do
      {:ok, adapter} ->
        case adapter.status(session) do
          :exited ->
            with :ok <- adapter.resume(session, input.body, Harness.context(session)),
                 do: :resumed

          _alive ->
            adapter.send(session, input.body)
        end

      :error ->
        :ok
    end
  end

  # After a restart: finishes a launch that was cut short, and notes when
  # an agent that should be working has gone. It is resumed when the next
  # input is delivered.
  defp recover(%{session: %Session{status: status} = session} = state)
       when status in ["starting", "running"] do
    case Harness.fetch(session.harness) do
      {:ok, adapter} ->
        cond do
          status == "starting" and is_nil(session.native_session_id) ->
            prepare_and_launch(state)

          # Nobody can say whether the agent read what was typed in before
          # it went, so that goes back in the queue for when it is resumed.
          adapter.status(session) == :exited ->
            state |> drop_compact() |> requeue_sent() |> signal_status("idle", "harness_exited")

          true ->
            state
        end

      :error ->
        state
    end
  end

  # A session that was waiting for a permission decision when the server
  # stopped: the caller that asked has gone, so the request cannot be
  # answered any more.
  defp recover(%{session: %Session{status: "waiting_input"}} = state) do
    case open_permission_requests(state.session.id) do
      [] ->
        state

      requests ->
        {_result, state} =
          transact(state, fn state ->
            state =
              Enum.reduce(requests, state, fn request, state ->
                {_event, state} = insert_event!(state, expired_event(request, "server_restarted"))
                state
              end)

            change_status!(state, "running", %{reason: "permission_expired"})
          end)

        recover(state)
    end
  end

  # A worker whose turn ended just before the server stopped: the check on
  # a stop without a report was lost with the process, so it is made
  # again. What the worker wrote last came with the signal and is gone.
  defp recover(%{session: %Session{status: "idle", kind: "worker"}} = state) do
    last =
      Repo.one(
        from e in Event,
          where: e.session_id == ^state.session.id,
          order_by: [desc: e.seq],
          limit: 1
      )

    case last do
      %Event{type: "status_changed", payload: %{"reason" => "turn_ended"}} ->
        schedule_stop_check(state, nil)

      _ ->
        state
    end
  end

  defp recover(state), do: state

  defp last_status_seq(session_id) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^session_id and e.type == "status_changed",
        select: max(e.seq)
    )
  end

  defp requeue_sent(state) do
    case inputs_in(state, ["sent"]) do
      [] ->
        state

      inputs ->
        {_result, state} =
          transact(state, fn state ->
            Enum.map_reduce(inputs, state, fn input, state ->
              input = input |> Ecto.Changeset.change(state: "queued") |> Repo.update!()

              insert_event!(state, %{
                type: "input_requeued",
                sender: input.sender,
                device: input.device,
                payload: %{input_seq: input.seq, reason: "harness_exited"}
              })
            end)
          end)

        state
    end
  end

  ## Permission requests

  # Records how a request ended, answers the caller that is waiting for it
  # and, when it was the last one open, lets the turn carry on.
  defp close_permission(state, request, event, answer) do
    {waiting, permissions} = Map.pop(state.permissions, request)
    Process.cancel_timer(waiting.timer)

    {_event, state} =
      transact(%{state | permissions: permissions}, fn state ->
        {event, state} = insert_event!(state, event)

        if permissions == %{} and state.session.status == "waiting_input" do
          {_session, state} = change_status!(state, "running", %{reason: event.type})
          {event, state}
        else
          {event, state}
        end
      end)

    GenServer.reply(waiting.from, answer)
    state
  end

  defp expire_permission(state, request, reason) do
    close_permission(state, request, expired_event(request, reason), {:error, :expired})
  end

  defp expire_permissions(state, reason) do
    state.permissions
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce(state, &expire_permission(&2, &1, reason))
  end

  defp expired_event(request, reason) do
    %{type: "permission_expired", payload: %{request: request, reason: reason}}
  end

  # Requests in the log that were neither answered nor marked as expired.
  defp open_permission_requests(session_id) do
    events =
      Repo.all(
        from e in Event,
          where:
            e.session_id == ^session_id and
              e.type in ["permission_requested", "permission_answered", "permission_expired"],
          order_by: e.seq
      )

    closed =
      for %{type: type, payload: payload} <- events,
          type != "permission_requested",
          do: payload["request"]

    for %{type: "permission_requested", seq: seq} <- events, seq not in closed, do: seq
  end

  defp permission_timeout do
    Application.get_env(:joseph, :permission_timeout, :timer.hours(24))
  end

  defp signal_status(state, to, reason) do
    {_session, state} = transact(state, &change_status!(&1, to, %{reason: reason}))
    maybe_deliver(state)
  end

  defp harness_failed(state, reason) do
    {lost, state} =
      transact(state, fn state ->
        {_event, state} =
          insert_event!(state, %{type: "harness_error", payload: %{reason: inspect(reason)}})

        if Session.transition_allowed?(state.session.status, "failed") do
          {lost, state} = lose_inputs!(state, "failed")
          {_session, state} = change_status!(state, "failed", %{reason: "harness_error"})
          {lost, state}
        else
          {[], state}
        end
      end)

    state = stop_harness(state)

    if state.session.status == "failed" do
      Joseph.Tasks.report_failure(state.session, "harness_error: #{inspect(reason)}")
      Joseph.Tasks.report_undelivered(state.session, lost, "failed")
    end

    state
  end

  defp stop_harness(state) do
    state = expire_permissions(state, "harness_stopped")

    with {:ok, adapter} <- Harness.fetch(state.session.harness) do
      adapter.stop(state.session)
    end

    state
  end

  # Removes what an archived session leaves on disk: the files written for
  # its harness, and its workspace unless another session still uses it.
  # A named workspace is the user's to remove, so it stays and nothing is
  # logged. A session with no directory of its own to work in was given
  # one to start in, and that goes.
  # Its files area stays, since the conversation may still show what is in
  # it; the user deletes that from the session's page.
  defp clean_up(state) do
    File.rm_rf(Path.join(Joseph.Paths.get(:runtime), state.session.id))

    case Workspaces.get(state.session.workspace_id) do
      nil ->
        remove_private_dir(state)

      %Workspace{type: "none"} = workspace ->
        Workspaces.release(workspace)
        remove_private_dir(state)

      # The direct lane's checkout is kept for the next task.
      %Workspace{lane: "direct"} ->
        state

      %Workspace{type: "named"} ->
        state

      workspace ->
        release_workspace(state, workspace)
    end
  end

  defp remove_private_dir(state) do
    File.rm_rf(Workspaces.private_dir(state.session.id))
    state
  end

  defp release_workspace(state, workspace) do
    payload = %{workspace_id: workspace.id, path: workspace.path}

    event =
      case Workspaces.release(workspace) do
        {:removed, _workspace} ->
          %{type: "workspace_removed", payload: payload}

        {:kept, reason} ->
          %{type: "workspace_kept", payload: Map.put(payload, :reason, kept(reason))}
      end

    {_event, state} = transact(state, &insert_event!(&1, event))
    state
  end

  defp kept({:git, output}), do: output
  defp kept(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp kept(reason), do: inspect(reason)

  # Runs `fun` in a transaction. `fun` takes the state and returns
  # `{result, state}`. Events inserted on the way are broadcast, in order,
  # once the transaction has committed.
  defp transact(state, fun) do
    before = state.session.status
    {:ok, {result, state}} = Repo.transaction(fn -> fun.(state) end)
    state.pending |> Enum.reverse() |> Enum.each(&Sessions.broadcast/1)
    # A change of status can make room for a task that is waiting.
    if state.session.status != before, do: Joseph.Tasks.Dispatcher.kick()
    {result, %{state | pending: []}}
  end

  defp insert_event!(state, attrs) do
    event = state.session.id |> Event.changeset(state.next_seq, attrs) |> Repo.insert!()

    {event,
     %{
       state
       | next_seq: event.seq + 1,
         pending: [event | state.pending],
         last_event_at: DateTime.utc_now()
     }}
  end

  # Whatever the session needed looking at for belongs to the status it
  # is leaving.
  defp change_status!(state, to, meta) do
    from = state.session.status
    now = DateTime.utc_now()

    # The start and the end are each written once: `starting` is only
    # reached from `queued`, and a closed session only goes on to `archived`.
    changes =
      cond do
        to == "archived" -> %{archived_at: now}
        to == "starting" -> %{started_at: state.session.started_at || now}
        to in ~w(completed failed cancelled) -> %{ended_at: state.session.ended_at || now}
        true -> %{}
      end

    session =
      state.session
      |> Ecto.Changeset.change(Map.merge(changes, %{status: to, attention: nil}))
      |> Repo.update!()

    state = %{state | status_seq: state.next_seq}

    {_event, state} =
      insert_event!(%{state | session: session}, %{
        type: "status_changed",
        sender: meta[:sender] || "server",
        device: meta[:device],
        payload: %{
          from: from,
          to: to,
          reason: meta[:reason],
          idempotency_key: meta[:idempotency_key]
        }
      })

    {session, drop_compact!(state, to)}
  end

  # A session that closes ends the compaction asked of it.
  defp drop_compact!(%{compact: %{} = compact} = state, to) do
    if to in Session.closed_statuses() do
      {_event, state} =
        insert_event!(state, %{
          type: "compact_failed",
          payload: %{reason: "interrupted", message: nil, request: compact.seq, open: false}
        })

      %{state | compact: nil, native: nil}
    else
      state
    end
  end

  defp drop_compact!(state, _to), do: state

  defp cancel_input!(state, input, meta) do
    input = input |> Ecto.Changeset.change(state: "cancelled") |> Repo.update!()

    {_event, state} =
      insert_event!(state, %{
        type: "input_cancelled",
        sender: meta[:sender] || "server",
        device: meta[:device],
        payload: %{
          input_seq: input.seq,
          reason: meta[:reason],
          idempotency_key: meta[:idempotency_key]
        }
      })

    {input, state}
  end

  defp queued_inputs(session_id) do
    from i in Input,
      where: i.session_id == ^session_id and i.state == "queued",
      order_by: i.seq
  end

  defp max_seq(schema, session_id) do
    Repo.one(from r in schema, where: r.session_id == ^session_id, select: max(r.seq)) || 0
  end
end
