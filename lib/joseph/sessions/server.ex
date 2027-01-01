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
  as expired. A request with `"screen" => true` stands for a prompt on the
  agent's screen (GitHub Copilot's), and once decided its answer is typed
  there too (`Joseph.Harness.answer_prompt/3`). It counts as answered only
  when that worked: one whose prompt has gone from the screen is closed as
  expired (`prompt_gone`), and one that could not be typed for another
  reason stays open. Nobody waits for its answer but the screen, so it
  stays open across a restart, and when its time runs out it is refused
  on the screen, so that the agent is not left at the prompt.
  """

  use GenServer, restart: :transient

  import Ecto.Query

  require Logger

  alias Joseph.Harness
  alias Joseph.Preferences
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Input, Session}
  alias Joseph.Tasks.{Endings, Handover}
  alias Joseph.Workspaces

  # Statuses in which the agent is waiting and the next input can be delivered.
  @ready ~w(idle waiting_input)

  @signals ~w(ready turn_started turn_ended turn_failed notification)
  # Events that speak to the user.
  @to_user ~w(user_notified reacted_to_user)
  # The events a conversation of Joseph's takes once it has ended: the
  # clean-up of its files after an archive, and nothing from its agent.
  @after_close ~w(files_removed files_kept workspace_removed workspace_kept)

  @closed Session.closed_statuses()

  # What a task is told when the usage limit that stopped it has reset.
  @carry_on """
  This message is from the Joseph server, not from the user and not from Joseph, the agent \
  that gave you your task. A usage limit stopped your last turn, and it has now reset. Carry \
  on with your task from where you stopped, and report through the joseph tools as before.\
  """

  # A wait whose time moves by more than this, in seconds, is reported
  # upstream again.
  @retold 3600

  def start_link(session_id) do
    GenServer.start_link(__MODULE__, session_id, name: via(session_id))
  end

  def via(session_id), do: {:via, Registry, {Joseph.Sessions.Registry, session_id}}

  @impl true
  def init(session_id) do
    Logger.metadata(session_id: session_id)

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
          # Which input, or the start of the agent (`nil`), has been held
          # back by a terminal that should have taken it, and since when, or
          # `:told` once that has been reported.
          waiting_since: nil,
          # When an input was typed and got no answer, until that is told.
          unconfirmed_since: nil,
          # Whether the agent's start ran out of time and is to be tried again.
          launch_held: false,
          # The number of the event that recorded the last change of status.
          status_seq: last_status_seq(session_id),
          # When the last event was written, for the check on a stall.
          # After a restart the count starts again.
          last_event_at: DateTime.utc_now(),
          # What the last check found the agent waiting at on its screen.
          screen_waiting: nil,
          # A signal the harness asked to be passed again while the turn
          # lasts, with the status change it came after.
          recheck: nil,
          # `:pending` from when the session closes in the middle of a
          # turn until the signal that ends that turn comes, once.
          final_turn: nil
        }

        schedule_agent_check()
        {:ok, state, {:continue, :recover}}
    end
  end

  @impl true
  def handle_continue(:recover, state),
    do: {:noreply, state |> recover() |> publish_attachments() |> maybe_deliver()}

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
    case harness_signal(state, event, data) do
      {:ok, event, data} ->
        if Session.closed?(state.session),
          do: closed_signal(state, event, data),
          else: state |> note_native_id(data) |> signal(event, data)

      :ignore ->
        reply(:ok, state)

      :again ->
        reply(:ok, %{state | recheck: {event, data, state.status_seq}})
    end
  end

  def handle_call({:request_permission, request}, from, state) do
    if Session.closed?(state.session) do
      reply({:error, {:closed, state.session.status}}, state)
    else
      # A prompt on the screen is pinned to what it is about as it opens,
      # so that the answer reaches only the prompt the person was shown.
      request =
        if request["screen"] == true,
          do: Harness.pin_prompt(state.session, request),
          else: request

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
      waiting = %{from: from, timer: timer, request: request}
      {:noreply, put_in(state.permissions[event.seq], waiting)}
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

      # A prompt on the screen counts as answered only once the answer is
      # typed there. One that has gone from the screen is closed; one that
      # could not be answered for another reason stays open.
      case answer_on_screen(state, state.permissions[request], decision) do
        :ok ->
          # The turn carries on, so input that waited for the answer can go in.
          reply(
            :ok,
            state |> close_permission(request, event, {:ok, decision}) |> maybe_deliver()
          )

        {:error, :no_prompt} ->
          state = expire_permission(state, request, "prompt_gone")
          reply({:error, :prompt_gone}, maybe_deliver(state))

        {:error, reason} ->
          reply({:error, {:not_delivered, reason}}, state)
      end
    else
      reply({:error, :not_pending}, state)
    end
  end

  def handle_call(:pending_permissions, _from, state) do
    reply(state.permissions |> Map.keys() |> Enum.sort(), state)
  end

  def handle_call({:append_event, attrs}, _from, state) do
    changeset = Event.changeset(state.session.id, state.next_seq, attrs)

    cond do
      not changeset.valid? ->
        reply({:error, changeset}, state)

      # A session that has closed says nothing more to the user. Joseph's
      # tools check that the caller is the conversation in use, but a reset
      # may come between that check and this write, and a message here
      # would reach the user, and their phone, from a conversation that
      # has ended.
      Ecto.Changeset.get_field(changeset, :type) in @to_user and Session.closed?(state.session) ->
        reply({:error, :conversation_ended}, state)

      # Nor does an ended conversation of Joseph's take anything else from
      # its agent, whose token still works: a memory change or a policy
      # decision from a call let in before the reset, or its bridge saying
      # it reconnected. Its log stays as it ended.
      state.session.kind == "coordinator" and Session.closed?(state.session) and
          Ecto.Changeset.get_field(changeset, :type) not in @after_close ->
        reply({:error, :conversation_ended}, state)

      true ->
        {event, state} = transact(state, &insert_event!(&1, attrs))
        reply({:ok, event}, state)
    end
  end

  # Runs `fun` here, only while the session is open, and writes the event
  # it returns, so that nothing can close the session between the change
  # `fun` makes and its record. `fun` returns `{:ok, result, event_attrs}`
  # or an error, which is passed back as it is.
  def handle_call({:while_open, fun}, _from, state) do
    if Session.closed?(state.session) do
      reply({:error, :closed}, state)
    else
      case guarded(fun) do
        {:ok, result, attrs} ->
          {_event, state} = transact(state, &insert_event!(&1, attrs))
          reply({:ok, result}, state)

        other ->
          reply(other, state)
      end
    end
  end

  # A question from the session's agent (`Joseph.Sessions.ask/3`). The look
  # at the open question, the move to `waiting_input` and the question's
  # event are one step here, so that no input delivered and no second call
  # can come between them (issue #226): an answer delivered as
  # the task starts to wait comes after its question in the log.
  def handle_call({:ask, question, meta}, _from, state) do
    from = state.session.status
    open = Sessions.open_question(state.session)

    cond do
      open && same_question?(open.payload["question"], question) ->
        reply({:ok, state.session, open, :open}, state)

      from != "waiting_input" and not Session.transition_allowed?(from, "waiting_input") ->
        reply({:error, {:invalid_transition, from, "waiting_input"}}, state)

      true ->
        payload =
          if open,
            do: %{question: question, replaces_open_question: true},
            else: %{question: question}

        {{session, event}, state} =
          transact(state, fn state ->
            {session, state} =
              if from == "waiting_input",
                do: {state.session, state},
                else: change_status!(state, "waiting_input", meta)

            {event, state} =
              insert_event!(state, %{
                type: "input_requested",
                sender: meta[:sender],
                payload: payload
              })

            {{session, event}, state}
          end)

        reply({:ok, session, event, :asked}, maybe_deliver(state))
    end
  end

  # A change to a task's wait for a usage limit to reset
  # (`Joseph.Tasks.Resets`): its time, its end because the limit has
  # reset, or its end because somebody said so. One that no longer waits
  # is left alone, which is what keeps a release from happening twice.
  def handle_call({:limit_wait, _change}, _from, %{session: %Session{wait_for: nil}} = state),
    do: reply({:error, :not_waiting}, state)

  def handle_call({:limit_wait, {:until, at, basis}}, _from, state) do
    state = wait_until(state, at, basis)
    reply({:ok, state.session}, state)
  end

  # The caller names the time it saw, nil for none. A wait that has been
  # moved since, or ended and begun again, is not the one it meant to
  # change.
  def handle_call({:limit_wait, {:until, at, basis, seen}}, from, state) do
    if same_time?(state.session.wait_until, seen),
      do: handle_call({:limit_wait, {:until, at, basis}}, from, state),
      else: reply({:error, :wait_moved}, state)
  end

  # `now` is the time of the pass. A request that was answered late, after
  # the pass let another task go in this one's place, is refused.
  def handle_call({:limit_wait, {:resume, seen, now}}, _from, state) do
    %Session{wait_for: harness, wait_until: known} = state.session

    cond do
      known == nil or not same_time?(known, seen) ->
        reply({:error, :wait_moved}, state)

      Joseph.Tasks.Resets.busy?(harness, now) ->
        reply({:error, :busy}, state)

      true ->
        state = resume_after_reset(state)
        reply({:ok, state.session}, state)
    end
  end

  # A task whose wait is called off starts now if it had not started. One
  # that stopped on the limit stays stopped, and says so, unless a message
  # of its own still waits for somebody's choice.
  def handle_call({:limit_wait, {:cancel, meta}}, _from, state) do
    %Session{status: status, attention: was, wait_until: known} = state.session
    attention = if status == "idle" and was != "message_unconfirmed", do: "turn_failed"
    payload = %{action: "cancelled", sender: meta[:sender]}
    state = end_wait(state, "limit_wait", payload, attention)
    if status == "queued", do: Joseph.Tasks.Dispatcher.kick()

    # The session upstream hears of a wait when its time is first known.
    # One called off before that has told it nothing of the failed turn.
    failed = status == "idle" && known == nil && last_turn_failed(state)

    state =
      if failed do
        report_turn_failed(state, atom_keys(failed.payload), failed.seq, %{wait_cancelled: true})
      else
        state
      end

    reply({:ok, state.session}, state)
  end

  # A worker says what it waits for, when that is not a person, and until
  # when (`Joseph.Tasks.declare_wait/4`). It takes effect when the turn
  # ends. A question that is open is what the task waits for, and it must
  # stay in sight, so nothing is recorded over it. A worker at rest can only
  # renew a wait it is in: a job it left in the background cannot say that
  # all is well after a failure or a stop, not even in the moments before
  # the reminder.
  def handle_call({:declare_wait, reason, until, meta}, _from, state) do
    cond do
      state.session.kind != "worker" or Session.closed?(state.session) ->
        reply({:error, :closed}, state)

      question_open?(state) ->
        reply({:error, :question_open}, state)

      state.session.status == "idle" and
          (state.session.wait_for != nil or
             state.session.attention not in ["waiting", "awaiting_peer"]) ->
        reply({:error, :stopped}, state)

      true ->
        {event, state} =
          transact(state, fn state ->
            insert_event!(state, %{
              type: "wait_declared",
              sender: meta[:sender],
              payload: %{reason: reason, until: until}
            })
          end)

        reply({:ok, event}, rest_waiting(state))
    end
  end

  # The regular look at a worker at rest with a wait on record
  # (`Joseph.Tasks.check_waits/1`). One whose time is up is told to look
  # again, once. One that lost the mark of its wait, as when a message that
  # was held back has been dropped, gets it back. The session upstream is
  # told of a worker that has waited for a day in all.
  def handle_call({:check_wait, now}, _from, state) do
    case state.session do
      %Session{kind: "worker", status: "idle", wait_for: nil, attention: attention}
      when attention in [nil, "waiting", "awaiting_peer"] ->
        case declared_wait(state) do
          nil -> reply(:ok, state)
          wait -> reply(:ok, state |> tell_of_long_wait(wait, now) |> rest_or_wake(wait, now))
        end

      _ ->
        reply(:ok, state)
    end
  end

  # The reply a worker waited for did not come in time, and Joseph has
  # been told (`Joseph.Messages.check/1`): the worker is idle with nothing
  # left to wait for, which needs looking at. The event tells the pages.
  def handle_call(:peer_wait_over, _from, state) do
    case state.session do
      %Session{kind: "worker", status: "idle", attention: "awaiting_peer"} = session ->
        if Joseph.Messages.awaiting_reply?(session.id) do
          reply(:ok, state)
        else
          {_event, state} =
            transact(state, fn state ->
              state = set_attention!(state, "peer_no_reply")
              insert_event!(state, %{type: "peer_wait_over", payload: %{}})
            end)

          reply(:ok, state)
        end

      _ ->
        reply(:ok, state)
    end
  end

  def handle_call({:set_status, to, meta}, from, state),
    do: handle_call({:set_status, to, meta, nil}, from, state)

  def handle_call({:set_status, to, meta, before}, from, state),
    do: handle_call({:set_status, to, meta, before, nil}, from, state)

  # `ending` is what a task that finishes says of itself
  # (`Joseph.Sessions.finish/4`). Whoever finished it settles what is then
  # owed, since storing artefacts can take long and calls this process.
  def handle_call({:set_status, to, meta, before, ending}, _from, state) do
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
      # which is a delivery that needs nothing from the harness. They stay
      # as they are until the caller says that it has shown them
      # (`:refusal_sent`), since this answer can come too late for it.
      to == "completed" and outstanding?(state) ->
        reply({:error, {:unread_input, outstanding(state)}}, state)

      true ->
        case run_before(before) do
          {:ok, events} ->
            # A last look at what the agent ran with, before the session closes.
            state = if to in Session.closed_statuses(), do: note_in_use(state, %{}), else: state

            {session, state} =
              transact(state, fn state ->
                state = insert_events!(state, events)
                {lost, state} = if to == "failed", do: lose_inputs!(state, to), else: {[], state}
                {session, state} = change_status!(state, to, meta)
                {session, end!(state, ending, lost)}
              end)

            if ending == nil and Session.closed?(session), do: Endings.settle(session.id)
            reply({:ok, session}, maybe_deliver(state))

          {:error, reason, events} ->
            {_, state} = transact(state, &{nil, insert_events!(&1, events)})
            reply({:error, reason}, state)
        end
    end
  end

  # Only what was shown counts: more may have arrived since, and the
  # session may have closed.
  def handle_call({:refusal_sent, seqs, meta}, _from, state) do
    case Enum.filter(outstanding(state), &(&1.seq in seqs)) do
      [] ->
        reply(:ok, state)

      inputs ->
        {_inputs, state} = transact(state, &calm(refused_completion!(&1, inputs, meta)))
        reply(:ok, publish_attachments(state))
    end
  end

  def handle_call(:last_turn_ended, _from, state) do
    session = state.session

    if Session.closed?(session) and session.status != "archived",
      do: reply(:ok, stop_harness(state)),
      else: reply(:ok, state)
  end

  def handle_call({:artefacts_stored, outcome}, _from, state) do
    owed = outcome.owed

    {answer, state} =
      transact(state, fn state ->
        case Endings.owed(state.session.id, "artefacts") do
          nil ->
            {{:ok, []}, state}

          ^owed ->
            stored = Joseph.Artefacts.insert!(outcome.rows)
            state = artefacts_event!(state, stored, outcome.given_up)
            Endings.report_given_up!(state.session.id, outcome.given_up)
            Endings.leave_artefacts!(state.session.id, outcome.left)
            {{:ok, stored}, state}

          _other ->
            {{:error, :changed}, state}
        end
      end)

    reply(answer, state)
  end

  # Asks the harness once what the session's agent runs with, or ran with.
  def handle_call(:refresh_in_use, _from, state) do
    state = note_in_use(state, %{})
    reply({:ok, state.session}, state)
  end

  # Nothing is recorded for a session that has closed, and it says so even
  # when it has that address already: a completion repeated after the user
  # archived the task must not add a pull request, nor be told it did.
  def handle_call({:set_pr_url, _url, _meta}, _from, %{session: session} = state)
      when session.status in @closed,
      do: reply({:error, {:closed, session.status}}, state)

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

  def handle_call({:files_removed, archived_at, event?}, _from, state) do
    now = DateTime.utc_now()

    {marked?, state} =
      transact(state, fn state ->
        {count, _} =
          Repo.update_all(
            from(s in Session,
              where: s.id == ^state.session.id and is_nil(s.files_removed_at),
              where: s.status == "archived" and s.archived_at == ^archived_at
            ),
            set: [files_removed_at: now]
          )

        cond do
          count == 0 ->
            {false, state}

          event? ->
            state = put_in(state.session.files_removed_at, now)
            {_event, state} = insert_event!(state, %{type: "files_removed", sender: "server"})
            {true, state}

          true ->
            {true, put_in(state.session.files_removed_at, now)}
        end
      end)

    reply(marked?, state)
  end

  # A report that an ended conversation left goes in ahead of whatever is
  # sent now. If it cannot, this input is taken all the same, a report
  # waits behind those that are owed (`next_queued/1`), and
  # `Joseph.Tasks.Endings.Watch` tries again. An input that is itself among
  # those owed is not queued a second time: its sender is given the one the
  # hand-over brings, which says when it was first sent and whether it may
  # have been read.
  def handle_call({:send_input, attrs}, _from, state) do
    {_taken, state} = take_over_reports(state)
    session = state.session
    changeset = Input.changeset(session.id, state.next_input_seq, attrs)
    key = Ecto.Changeset.get_field(changeset, :idempotency_key)
    sender = Ecto.Changeset.get_field(changeset, :sender)

    # A key is the sender's own, so another sender's input with the same
    # key is not this one (review of #227).
    existing =
      key && sender &&
        (Repo.get_by(Input, session_id: session.id, sender: sender, idempotency_key: key) ||
           (session.kind == "coordinator" && Handover.owed_input(sender, key)))

    cond do
      existing ->
        reply({:ok, existing}, state)

      Session.closed?(session) ->
        reply({:error, {:not_accepting_input, session.status}}, state)

      not changeset.valid? ->
        reply({:error, changeset}, state)

      true ->
        # Whoever sends a waiting task a message has chosen what it does
        # next, so it is not also told to carry on. One that has not
        # started keeps its wait: the message joins its brief.
        state =
          if session.wait_for && session.status != "queued" && sender != "server",
            do: end_wait(state, "limit_wait", %{action: "cancelled", sender: sender}),
            else: state

        # Nor does the server's own word to carry on, if the agent has not
        # been given it yet, go in ahead of what somebody else now says.
        state =
          if session.wait_released_at && sender != "server",
            do: drop_carry_on(state, sender),
            else: state

        case queue_input(state, changeset, attrs) do
          {%Input{} = input, state} ->
            # Read again, so the caller sees what became of the input: it
            # may have gone to the agent already.
            state = maybe_deliver(state)
            reply({:ok, Repo.get_by!(Input, session_id: input.session_id, seq: input.seq)}, state)

          {{:error, _reason} = refused, state} ->
            reply(refused, state)
        end
    end
  end

  def handle_call(:take_over_reports, _from, state) do
    {taken, state} = take_over_reports(state)
    reply(taken, maybe_deliver(state))
  end

  def handle_call({:cancel_input, input_seq, meta}, _from, state) do
    case Repo.get_by(Input, session_id: state.session.id, seq: input_seq) do
      nil ->
        reply({:error, :not_found}, state)

      # The agent has it, or has it in hand whether or not it has read it.
      %Input{state: given} when given in ["delivered", "sent"] ->
        reply({:error, :already_delivered}, state)

      %Input{state: waiting} = input when waiting in ["queued", "unconfirmed"] ->
        {input, state} = transact(state, &calm(cancel_input!(&1, input, meta)))
        reply({:ok, input}, state |> rest_without_carry_on(input) |> maybe_deliver())

      input ->
        reply({:ok, input}, state)
    end
  end

  # The user gives up a message that waits. Whatever types it does so in
  # this process, so one that is still queued here is not on its way,
  # unless the agent was started with it. A start takes the oldest input
  # with it and may be under way, so nothing is dropped during one.
  def handle_call({:drop_waiting, input_seq, meta}, _from, state) do
    with %Session{status: status} when status != "starting" <- state.session,
         %Input{state: "queued"} = input <-
           Repo.get_by(Input, session_id: state.session.id, seq: input_seq),
         false <- launched_with?(state, input) do
      {input, state} = transact(state, &cancel_input!(&1, input, meta))
      state = rest_without_carry_on(state, input)
      # The messages behind it go on.
      state = %{state | held: nil, waiting_since: nil} |> maybe_deliver() |> check_waiting()
      reply({:ok, input}, state)
    else
      _ -> reply({:error, :settled}, state |> maybe_deliver() |> check_waiting())
    end
  end

  # What a person chose about an input that is not known to have arrived.
  # `hold` is the number of the event that said so, so a choice made twice,
  # or on a page that is out of date, changes nothing about a later try.
  def handle_call({:resolve_input, hold, action, meta}, _from, state) do
    case unconfirmed(state) do
      %Input{} = input when is_integer(hold) ->
        if told(state, input) == hold do
          {input, state} = transact(state, &calm(resolve_input!(&1, input, action, meta)))
          # One that has to wait now says so at once.
          state = state |> maybe_deliver() |> check_waiting()
          reply({:ok, Repo.get_by!(Input, session_id: input.session_id, seq: input.seq)}, state)
        else
          reply({:error, :settled}, state)
        end

      _ ->
        reply({:error, :settled}, state)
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
        # The agent is stopped before the session is marked cancelled, so
        # that a cancelled session's agent has gone for certain: a reset
        # starts the next conversation only once the last one's agent has
        # stopped. Its permission requests expire while the session is
        # still open, and a closed conversation's log takes nothing more.
        state = expire_permissions(state, "harness_stopped")

        case stop_agent(state) do
          {:ok, state} -> cancel!(state, meta)
          {{:error, reason}, state} -> reply({:error, {:harness_not_stopped, reason}}, state)
        end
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
        reply({:ok, session}, state |> stop_harness() |> remove_runtime())
    end
  end

  # Undoes an archive: the session goes back to the status it was archived
  # from. What archiving removed from disk stays removed.
  def handle_call({:unarchive, meta}, _from, state) do
    status = state.session.status

    cond do
      status in ~w(completed failed cancelled) ->
        reply({:ok, state.session}, state)

      status != "archived" ->
        reply({:error, {:invalid_transition, status, "unarchived"}}, state)

      true ->
        to = archived_from(state.session.id)
        {session, state} = transact(state, &change_status!(&1, to, meta))
        reply({:ok, session}, state)
    end
  end

  @impl true
  def handle_info({:permission_timeout, request}, state) do
    case Map.fetch(state.permissions, request) do
      {:ok, waiting} ->
        # Nobody decided in time. A prompt on the screen would otherwise
        # hold the agent for good, so it is refused there; if the refusal
        # could not be typed for a reason that may pass, it is tried again
        # a little later, and the request stays open until then.
        case refuse_on_screen(state, waiting) do
          :retry ->
            timer = Process.send_after(self(), {:permission_timeout, request}, refuse_retry())
            waiting = %{waiting | timer: timer} |> Map.update(:tries, 1, &(&1 + 1))
            {:noreply, put_in(state.permissions[request], waiting)}

          refused ->
            {:noreply, state |> expire_permission(request, "timeout", refused) |> maybe_deliver()}
        end

      :error ->
        {:noreply, state}
    end
  end

  # The moment allowed after a turn ended is over. If the session has not
  # moved since, the worker stopped without a report.
  def handle_info({:unreported_stop, status_seq, text}, state) do
    {:noreply, unreported_stop(state, status_seq, text)}
  end

  # An agent whose process has gone in the middle of a turn will never
  # report that the turn ended, so the session fails instead of waiting.
  def handle_info(:check_agent, state) do
    case recheck_signal(state) do
      {:reply, _reply, state} -> check_agent(state)
      {:stop, reason, _reply, state} -> {:stop, reason, state}
    end
  end

  def handle_info({:workspace_prepared, workspace_id, result}, state) do
    {:noreply, workspace_prepared(state, workspace_id, result)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A signal is passed to the harness with the session as the server has
  # it, and when the turn it is in began.
  defp harness_signal(state, event, data) do
    began = Joseph.Sessions.turn_started_at(state.session.id)
    Harness.signal(%{state.session | turn_started_at: began}, event, data)
  end

  # Passes again a signal the harness could not settle before, while the
  # session is still in the turn it came in.
  defp recheck_signal(%{recheck: {event, data, status_seq}, status_seq: status_seq} = state)
       when state.session.status in ["starting", "running"] do
    case harness_signal(state, event, data) do
      {:ok, event, data} -> %{state | recheck: nil} |> note_native_id(data) |> signal(event, data)
      :ignore -> {:reply, :ok, %{state | recheck: nil}}
      :again -> {:reply, :ok, state}
    end
  end

  defp recheck_signal(state), do: {:reply, :ok, %{state | recheck: nil}}

  defp check_agent(state) do
    session = state.session
    launched? = session.status == "running" or session.native_session_id != nil

    presence =
      with true <- session.status in ["starting", "running"] and launched?,
           {:ok, adapter} <- Harness.fetch(session.harness),
           do: adapter.status(session)

    state =
      case presence do
        :exited -> agent_gone(state)
        # A terminal that did not answer now is not asked for its screen
        # as well: each question would hold this process up again.
        :unknown -> state
        _ -> state |> check_screen() |> check_stall()
      end

    state =
      state
      |> check_progress()
      |> relay_progress()
      |> check_in_use()
      |> check_unconfirmed()

    unless Session.closed?(state.session), do: schedule_agent_check()

    state =
      cond do
        presence == :unknown -> state
        # A start that ran out of time (`launch/1`) is tried again.
        state.launch_held -> launch_again(%{state | launch_held: false})
        # Input the agent could not take a moment ago is tried again.
        true -> maybe_deliver(state)
      end

    {:noreply, check_waiting(state)}
  end

  # The agent of a session in a turn has gone while the server was up. If
  # it ended by itself, the session fails. If the whole terminal server
  # ended and took every agent with it, as when tmux is killed, the turn
  # was only interrupted. Another session may have started a new one since,
  # so one that is younger than the turn counts as well. When nobody can
  # say, the next check asks again.
  defp agent_gone(state) do
    began = Sessions.turn_started_at(state.session.id) || state.session.started_at

    case Harness.terminal_since(state.session) do
      :none ->
        interrupted(state)

      {:ok, since} ->
        if began && DateTime.after?(since, began),
          do: interrupted(state),
          else: harness_failed(state, agent_exit(state.session))

      {:error, _reason} ->
        state
    end
  end

  # An agent that went when its sandbox's memory limit had struck fails
  # with that said, in words.
  defp agent_exit(session) do
    case Joseph.Sandbox.memory_report(session) do
      nil -> :agent_exited
      text -> {:memory, text}
    end
  end

  # The agent went in the middle of a turn through no fault of its own. The
  # session stays open and idle, and its next input resumes the agent with
  # its context. Nobody can say whether the agent read what was typed in
  # before it went, so that goes back in the queue, and an input that waits
  # resumes the agent at once. A task with none would sit there with nobody
  # told, so the session upstream is told. It is told before the status
  # changes: a server that stops in between tells it again with the same
  # key, which counts once. Joseph has nobody to report to.
  defp interrupted(state) do
    state =
      state |> expire_permissions("harness_exited") |> requeue_sent() |> drop_progress_reminders()

    if state.session.kind == "worker" and not outstanding?(state),
      do: Joseph.Tasks.report_interrupted(state.session, state.status_seq)

    signal_status(state, "idle", "harness_exited")
  end

  # Not if it was cancelled or launched some other way in the meantime. An
  # agent that started after all is taken over.
  defp launch_again(%{session: %Session{status: "starting", native_session_id: nil}} = state),
    do: resume_launch(state)

  defp launch_again(state), do: maybe_deliver(state)

  defp schedule_agent_check do
    if interval = Application.get_env(:joseph, :agent_check_interval, 5_000) do
      Process.send_after(self(), :check_agent, interval)
    end
  end

  # An archived session has nothing left to do, so its process stops.
  # A function run in this process must not take the session down with it.
  defp guarded(fun) do
    fun.()
  rescue
    error -> {:error, {:raised, Exception.message(error)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # The work that goes with a change of status (`Joseph.Sessions.set_status/4`).
  defp run_before(nil), do: {:ok, []}

  defp run_before(fun) do
    case guarded(fun) do
      {:ok, events} when is_list(events) -> {:ok, events}
      {:error, reason, events} when is_list(events) -> {:error, reason, events}
      {:error, reason} -> {:error, reason, []}
      other -> {:error, {:unexpected, other}, []}
    end
  end

  defp insert_events!(state, events) do
    Enum.reduce(events, state, fn attrs, state -> state |> insert_event!(attrs) |> elem(1) end)
  end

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
  defp maybe_deliver(%{session: %Session{status: status}, permissions: permissions} = state)
       when status in @ready and permissions == %{} do
    case next_queued(state) do
      nil ->
        hold_message(state)

      input ->
        case hand_over(state, input) do
          :ok ->
            {_session, state} = transact(state, &deliver!(&1, input))
            # More can follow it, in a harness that takes input mid-turn.
            maybe_deliver(%{publish_attachments(state) | held: nil})

          :unsure ->
            not_confirmed(state, input)

          {:hold, reason} ->
            note_held(state, input, reason)

          {:error, :timeout} ->
            note_held(state, input, :terminal_timeout)

          {:workspace, reason} ->
            workspace_failed(state, reason)

          # A resume that the harness refused because the policy cannot be
          # read. The task is not lost to a slip in a file: its message
          # waits, and goes in once the file is mended.
          {:error, {:invalid_policy, _problems}} ->
            note_held(state, input, :policy)

          # The same for a machine whose Claude Code settings switch off the
          # hook that asks before a connector is used.
          {:error, {:gate_off, _problems}} ->
            note_held(state, input, :gate_off)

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
      given =
        if launched_with?(state, input),
          do: :ok,
          else: type_in(state, input, adapter, :interject)

      case given do
        :ok ->
          {_input, state} = transact(state, &mark_sent!(&1, input))
          maybe_deliver(%{publish_attachments(state) | held: nil})

        :unsure ->
          not_confirmed(state, input)

        {:hold, reason} ->
          note_held(state, input, reason)

        {:error, :timeout} ->
          note_held(state, input, :terminal_timeout)

        {:error, reason} ->
          if adapter.status(state.session) == :exited,
            do: agent_gone(state),
            else: harness_failed(state, reason)
      end
    else
      _ -> state
    end
  end

  defp maybe_deliver(state), do: state

  # Has the adapter type the input into the agent's terminal. That it may
  # have arrived is written down just before it is typed, so that a server
  # that stops in the middle holds the input (`not_confirmed/2`) and does
  # not send it twice. An error puts it back. The text of an input that a
  # person chose to send again may still be in the agent's box, so until
  # that one has gone in, text is typed only into a prompt that is known to
  # be empty.
  defp type_in(state, input, adapter, operation) do
    opts = [typing: fn -> set_input!(input, "unconfirmed") end]

    given =
      if resent_waits?(state),
        do: adapter.send(state.session, input.body, [check: true] ++ opts),
        else: apply(adapter, operation, [state.session, input.body, opts])

    with {:error, _reason} <- given, do: set_input!(input, "queued")
    given
  end

  # An agent in the sandbox sees only the attachments put in its own
  # folder (`Joseph.Sandbox.attach/2`). The files of a message go there
  # only once the agent is known to have the message: one that is held,
  # or cancelled while it waits, gives its files to nobody. This
  # is called after each change that says the agent has a message, and
  # after a restart, for a server that stopped between the two. A task
  # whose files cannot be put there would work without them and say
  # nothing, so it fails.
  defp publish_attachments(%{session: %Session{sandbox: true} = session} = state) do
    folders =
      if Session.closed?(session), do: [], else: Joseph.Attachments.folders_for(session.id)

    with [_ | _] <- folders,
         {:error, reason} <- Joseph.Sandbox.attach(session.id, folders) do
      harness_failed(state, {:attachments, reason})
    else
      _ -> state
    end
  end

  defp publish_attachments(state), do: state

  # Before an agent is started or resumed nothing runs in its sandbox, so
  # its folder of attachments is made to hold the files of the messages
  # it has had and no others. An earlier launch may have put there the
  # files of the message it was to start with (`Joseph.Sandbox.plan/3`)
  # and then not started: that message may have been cancelled since.
  defp reconcile_attachments(%Session{sandbox: true, id: id}) do
    folders = Joseph.Attachments.folders_for(id)

    with {:ok, dir} <- Joseph.Sandbox.attach(id, folders),
         :ok <- clear(dir, Enum.map(folders, &Path.basename/1)) do
      :ok
    else
      {:error, reason} -> {:error, {:attachments, reason}}
    end
  end

  defp reconcile_attachments(_session), do: :ok

  # Removes every folder in `dir` but those named in `keep`.
  defp clear(dir, keep) do
    with {:ok, names} <- File.ls(dir),
         :ok <- Enum.find_value(names -- keep, :ok, &remove(Path.join(dir, &1))) do
      :ok
    else
      {:error, reason} ->
        Logger.error("Could not clear the attachments in #{dir}: #{Joseph.Failure.name(reason)}")
        {:error, reason}
    end
  end

  defp remove(path) do
    case File.rm_rf(path) do
      {:ok, _removed} -> nil
      {:error, reason, _file} -> {:error, reason}
    end
  end

  # Whether an input that a person chose to send again is still to go in.
  defp resent_waits?(state), do: state |> inputs_in(["queued"]) |> Enum.any?(&sent_again?/1)

  defp sent_again?(input) do
    match?(
      %Event{type: "input_requeued", payload: %{"reason" => "send_again"}},
      Sessions.last_doubt(input.session_id, input.seq)
    )
  end

  defp set_input!(input, to) do
    Repo.update_all(
      from(i in Input,
        where: i.session_id == ^input.session_id and i.seq == ^input.seq and i.state != ^to
      ),
      set: [state: to, updated_at: DateTime.utc_now()]
    )
  end

  # Not known whether the agent has the input. Nothing is typed until
  # somebody chooses, or the agent itself says that it has it
  # (`confirm_by_prompt/2`). A hook that says so may be on its way, so
  # nobody is told at once: the check on the agent does it
  # (`check_unconfirmed/1`).
  defp not_confirmed(state, input) do
    Logger.warning(
      "The terminal of #{state.session.id} did not answer while input #{input.seq} was typed, " <>
        "so it is not known whether it arrived"
    )

    %{state | held: nil, unconfirmed_since: now_ms()}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp unconfirmed(state), do: state |> inputs_in(["unconfirmed"]) |> List.first()

  # The number of the event that said the input is not known to have
  # arrived, if nothing has been chosen about it since.
  defp told(state, input) do
    case Sessions.last_doubt(state.session.id, input.seq) do
      %Event{type: "input_unconfirmed", seq: seq} -> seq
      _ -> nil
    end
  end

  # Says, once for each try, that it is not known whether an input arrived:
  # in the log, which is what the page shows it from, and upstream.
  defp check_unconfirmed(state) do
    grace = Application.get_env(:joseph, :unconfirmed_grace, 5_000)
    input = unconfirmed(state)

    cond do
      input == nil or told(state, input) != nil ->
        state

      # The server stopped while it was typed.
      state.unconfirmed_since == nil ->
        check_unconfirmed(%{state | unconfirmed_since: now_ms()})

      now_ms() - state.unconfirmed_since < grace ->
        state

      # A reminder of the server's own is not worth a question, and one
      # that was lost does no harm.
      progress_reminder?(input) ->
        {_input, state} = transact(state, &cancel_input!(&1, input, %{reason: "not_confirmed"}))
        %{state | unconfirmed_since: nil}

      true ->
        {event, state} =
          transact(state, fn state ->
            state = set_attention!(state, "message_unconfirmed")

            insert_event!(state, %{
              type: "input_unconfirmed",
              sender: input.sender,
              device: input.device,
              payload: %{input_seq: input.seq, body: input.body}
            })
          end)

        Joseph.Tasks.report_unconfirmed(state.session, input, event.seq)
        %{state | unconfirmed_since: nil}
    end
  end

  # An agent's hook that gives the text of the prompt it has taken settles
  # an input it was not known to have, also one that waits to be sent
  # again. Where the session has had the same text twice, the hook may be
  # about the other one, so it settles nothing.
  defp confirm_by_prompt(state, %{"prompt" => prompt}) when is_binary(prompt) do
    with %Input{} = input <- unconfirmed(state) || next_queued(state),
         %Input{state: "unconfirmed"} <- Sessions.known(input),
         true <- same_text?(input.body, prompt),
         [_only] <- Enum.filter(bodies(state), &same_text?(&1, prompt)) do
      {_input, state} =
        transact(state, fn state ->
          payload = %{body: input.body, reason: "seen_by_agent"}
          state |> mark_delivered!(input, payload) |> calm()
        end)

      %{publish_attachments(state) | unconfirmed_since: nil}
    else
      _ -> state
    end
  end

  defp confirm_by_prompt(state, _data), do: state

  defp bodies(state),
    do: Repo.all(from i in Input, where: i.session_id == ^state.session.id, select: i.body)

  defp same_text?(a, b), do: plain_text(a) == plain_text(b)
  defp plain_text(text), do: text |> String.replace(["\r\n", "\r"], "\n") |> String.trim()

  # Takes the mark off a session that no longer waits for that choice, in
  # the transaction that settles it, so that a page that looks again at its
  # event finds the mark gone.
  defp calm({result, %{session: %Session{attention: "message_unconfirmed"}} = state}),
    do: {result, set_attention!(state, kept_attention(state, state.session.status))}

  defp calm({result, state}), do: {result, state}

  defp resolve_input!(state, input, "drop", meta), do: cancel_input!(state, input, meta)

  defp resolve_input!(state, input, "send_again", meta) do
    input = input |> Ecto.Changeset.change(state: "queued") |> Repo.update!()

    {_event, state} =
      insert_event!(state, %{
        type: "input_requeued",
        sender: meta[:sender] || "server",
        device: meta[:device],
        payload: %{input_seq: input.seq, reason: "send_again"}
      })

    {input, state}
  end

  # Whether the agent was started with this input already, by a launch that
  # the server stopped too soon after to have written down.
  defp launched_with?(state, input), do: given_at_launch(state, input) == :given

  # `:given` when it was, the error of a launch in the sandbox that is over
  # and failed, and nil otherwise.
  defp given_at_launch(state, %Input{seq: seq}) do
    case Harness.last_launch(state.session) do
      {:ran, %{input_seq: ^seq}} -> :given
      {:error, {:sandbox, _why}} = failed -> failed
      _ -> nil
    end
  end

  # A task that waits for the answer to its question is given that answer
  # (`Joseph.Needs.Answer`) and what the server itself sends. Everything
  # else waits until the question has been answered, so that it is not
  # taken for the answer. Nothing goes past an input that is not known to
  # have arrived.
  #
  # While an ended conversation's reports are still to be handed over,
  # Joseph is given what the user wrote and nothing else: every report
  # waits in the queue behind those that are owed.
  defp next_queued(state), do: if(unconfirmed(state), do: nil, else: next_in_line(state))

  defp next_in_line(%{session: %Session{kind: "coordinator"}} = state) do
    query = queued_inputs(state.session.id)
    query = if Handover.owed?(), do: where(query, sender: "user"), else: query
    Repo.one(limit(query, 1))
  end

  defp next_in_line(%{session: %Session{status: "waiting_input"} = session} = state) do
    query = queued_inputs(state.session.id)

    query =
      case Sessions.open_question(session) do
        nil -> query
        asked -> from i in query, as: :input, where: i.sender == "server" or exists(answer(asked))
      end

    Repo.one(limit(query, 1))
  end

  defp next_in_line(state), do: Repo.one(state.session.id |> queued_inputs() |> limit(1))

  # The answer to the question `asked`, and not to one before it.
  defp answer(asked) do
    from a in Joseph.Needs.Answer.live("task:#{asked.session_id}:#{asked.seq}"),
      where:
        a.session_id == parent_as(:input).session_id and a.input_seq == parent_as(:input).seq,
      select: 1
  end

  # Nothing could be delivered: if a message that is no answer to the open
  # question is what waits, the log says so, once.
  defp hold_message(%{session: %Session{status: "waiting_input"}} = state) do
    case Repo.one(limit(queued_inputs(state.session.id), 1)) do
      nil -> state
      input -> note_held(state, input, :open_question)
    end
  end

  defp hold_message(state), do: state

  defp take_over_reports(%{session: %Session{kind: "coordinator"}} = state) do
    if Session.closed?(state.session) or not in_use?(state.session) do
      {{:error, :nobody_upstream}, state}
    else
      Enum.reduce_while(Handover.waiting(), {:ok, state}, fn ending, {:ok, state} ->
        case take_over(state, ending) do
          {:ok, state} -> {:cont, {:ok, state}}
          error -> {:halt, {error, state}}
        end
      end)
    end
  catch
    kind, reason -> {{:error, Joseph.Failure.describe(kind, reason, __STACKTRACE__)}, state}
  end

  defp take_over_reports(state), do: {{:error, :nobody_upstream}, state}

  # Queues the reports of one ended conversation and crosses them off, all
  # or none. Masking them can take long, so it is done first. Whether a
  # question is still open is looked up in the transaction, so that no
  # answer can come between. A failure must not take Joseph's process down
  # with it.
  defp take_over(state, ending) do
    inputs = Handover.inputs(ending)

    transact(state, fn state ->
      if Handover.current?(ending) do
        state = inputs |> Enum.reject(&Handover.settled?/1) |> Enum.reduce(state, &take_report!/2)
        Endings.cross_off!(ending.session_id, "handover")
        {:ok, state}
      else
        {:ok, state}
      end
    end)
  catch
    kind, reason -> {:error, Joseph.Failure.describe(kind, reason, __STACKTRACE__)}
  end

  # One this conversation was sent already is not sent again.
  defp take_report!(%{sender: sender, idempotency_key: key} = attrs, state) do
    id = state.session.id

    if key && Repo.get_by(Input, session_id: id, sender: sender, idempotency_key: key) do
      state
    else
      changeset =
        id
        |> Input.changeset(state.next_input_seq, attrs)
        |> Ecto.Changeset.put_change(:carried_over, true)

      {_input, state} = queue_input!(state, changeset, attrs, nil)
      state
    end
  end

  # What an input answers is decided here, in the transaction that settles
  # it, so that one question is answered once: a second button is refused,
  # and a second reply is marked as a further one (`Joseph.Needs.admit/3`),
  # unless it only repeats the one before.
  defp queue_input(state, changeset, attrs) do
    sender = Ecto.Changeset.get_field(changeset, :sender)

    transact(state, fn state ->
      case Joseph.Needs.admit(state.session, sender, attrs) do
        {:ok, %{follows: _} = follows} ->
          body = Joseph.Needs.carry(Ecto.Changeset.get_field(changeset, :body), follows)

          if Joseph.Needs.repeated?(state.session.id, body),
            do: {{:error, {:answered, attrs[:text]}}, state},
            else: queue_input!(state, changeset, attrs, follows)

        {:ok, answers} ->
          queue_input!(state, changeset, attrs, answers)

        {:error, _reason} = refused ->
          {refused, state}
      end
    end)
  end

  defp queue_input!(state, changeset, attrs, answers) do
    body = Ecto.Changeset.get_field(changeset, :body)
    whole = Joseph.Needs.carry(body, answers)
    attrs = if whole == body, do: attrs, else: Map.put_new(attrs, :text, body)
    input = changeset |> Ecto.Changeset.put_change(:body, whole) |> Repo.insert!()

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
          |> Joseph.Topics.payload(attrs)
          |> Joseph.Replies.payload(attrs)
          |> then(fn payload ->
            # A further reply claims nothing (`Joseph.Needs.project/2`).
            if match?(%{keys: _}, answers),
              do: Map.put(payload, :answers, answers),
              else: payload
          end)
      })

    # A peer's message names the input it became, which is how it is told
    # from any other input (`next_queued/1`).
    case attrs[:message_id] do
      id when is_integer(id) ->
        Repo.update_all(from(m in Joseph.Messages.Message, where: m.id == ^id),
          set: [input_seq: input.seq]
        )

      _ ->
        :ok
    end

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
    if reason == :terminal_timeout do
      Logger.warning(
        "The terminal of #{state.session.id} did not answer in time, so input #{input.seq} " <>
          "stays queued and is tried again"
      )
    end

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

  # An input is tried again for as long as it takes, and so is a start, but
  # not in silence. One held back for `:waiting_after` by a terminal that
  # does not answer, or by text in the box of an agent that has nothing to
  # do, is marked for the page and reported upstream, once. During a turn a
  # box with text in it, or a dialog, is no trouble: the input waits for the
  # turn to end. An input that a person has just sent again is another
  # matter: it is marked at once, also during a turn, so that they see that
  # it waits and why.
  defp check_waiting(state) do
    limit = Application.get_env(:joseph, :waiting_after, :timer.minutes(2))

    case kept_waiting(state) do
      nil ->
        wait_over(%{state | waiting_since: nil})

      {input, reason} ->
        seq = input && input.seq
        since = waiting_since(state, seq)
        waited = if since == :told, do: 0, else: now_ms() - since
        due? = limit != nil and since != :told and waited >= limit
        payload = %{input_seq: seq, reason: to_string(reason), minutes: div(waited, 60_000)}

        state = %{state | waiting_since: {seq, if(due?, do: :told, else: since)}}
        # Told already, and marked again after a turn that took the mark off.
        mark? = due? or since == :told or resent_waits?(state)
        state = if mark?, do: mark_waiting(state, payload), else: state
        if due?, do: Joseph.Tasks.report_waiting(state.session, input, payload)
        state
    end
  end

  defp waiting_since(%{waiting_since: {seq, since}}, seq), do: since
  defp waiting_since(_state, _seq), do: now_ms()

  defp mark_waiting(%{session: %Session{attention: "message_waiting"}} = state, _payload),
    do: state

  defp mark_waiting(state, payload) do
    {_event, state} =
      transact(state, fn state ->
        state = set_attention!(state, "message_waiting")
        insert_event!(state, %{type: "input_waiting", payload: payload})
      end)

    state
  end

  # A wait can end with nothing delivered, as when a turn begins. The event
  # is what has the pages look again.
  defp wait_over(%{session: %Session{attention: "message_waiting"}} = state) do
    {_event, state} =
      transact(state, fn state ->
        state |> set_attention!(nil) |> insert_event!(%{type: "input_wait_over"})
      end)

    state
  end

  defp wait_over(state), do: state

  # Takes the mark of a wait off with the event that ends it, which is what
  # has the pages look again. If more still waits, it is marked again.
  defp moved_on(%{session: %Session{attention: "message_waiting"}} = state),
    do: set_attention!(state, nil)

  defp moved_on(state), do: state

  defp kept_waiting(%{launch_held: true} = state),
    do: {Repo.one(state.session.id |> queued_inputs() |> limit(1)), :not_started}

  defp kept_waiting(%{held: {seq, reason}, session: %Session{status: status}} = state)
       when reason != :open_question do
    with true <- reason == :terminal_timeout or status in @ready or resent_waits?(state),
         %Input{seq: ^seq} = input <- next_queued(state),
         false <- progress_reminder?(input) do
      {input, reason}
    else
      _ -> nil
    end
  end

  defp kept_waiting(_state), do: nil

  # The agent was waiting and has been given the input, which starts a turn.
  defp deliver!(state, input) do
    {_input, state} = mark_delivered!(state, input, %{body: input.body})
    change_status!(state, "running", %{reason: "input_delivered"})
  end

  defp mark_delivered!(state, input, payload) do
    input = input |> Ecto.Changeset.change(state: "delivered") |> Repo.update!()

    {_event, state} =
      state
      |> moved_on()
      |> insert_event!(%{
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
      state
      |> moved_on()
      |> insert_event!(%{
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

  # A try that copied nothing and gave nothing up has nothing to say.
  defp artefacts_event!(state, [], []), do: state

  defp artefacts_event!(state, stored, given_up) do
    fields = [:id, :kind, :path, :vault_path, :summary]
    payload = %{artefacts: Enum.map(stored, &Map.take(&1, fields))}

    payload =
      if given_up == [],
        do: payload,
        else: Map.put(payload, :not_copied, Enum.map(given_up, &Map.take(&1, ~w(path reason))))

    {_event, state} =
      insert_event!(state, %{type: "artefacts_stored", sender: "server", payload: payload})

    state
  end

  # The inputs were shown to the agent in the answer that refused its
  # completion, and are delivered by that.
  defp refused_completion!(state, inputs, meta) do
    {inputs, state} =
      Enum.map_reduce(inputs, state, fn input, state ->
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

  defp requeue!(state, input) do
    input |> Ecto.Changeset.change(state: "queued") |> Repo.update!()

    insert_event!(state, %{
      type: "input_requeued",
      sender: input.sender,
      device: input.device,
      payload: %{input_seq: input.seq, reason: "harness_exited"}
    })
  end

  defp undelivered!(state, input, reason) do
    input |> Ecto.Changeset.change(state: "undelivered") |> Repo.update!()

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
  end

  # Marks the inputs the agent may not have read as `undelivered`, for a
  # session that is ending without them. Returns them as they were, so the
  # caller can say which had been sent and which had not.
  defp lose_inputs!(state, reason) do
    inputs = state |> outstanding() |> Enum.map(&Sessions.known/1)

    state =
      Enum.reduce(inputs, state, fn input, state ->
        {_event, state} = undelivered!(state, input, reason)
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
  # with the signal (Claude Code's `last_assistant_message`). A conversation
  # that has ended, as a reset ends one, takes nothing more: its agent may
  # still finish a turn with the old token, and what it wrote would reach
  # the user as a message from Joseph.
  defp relay_reply(%{session: %Session{kind: "coordinator"}} = state, %{} = data) do
    text = data["last_assistant_message"]

    if is_binary(text) and String.trim(text) != "" and not Session.closed?(state.session) and
         in_use?(state.session) and not said_enough?(state) do
      tags = Joseph.Projects.tags(state.session, nil)
      # Its topics are worked out as for a message that names none.
      {:ok, topics, answers, topics_source} =
        Joseph.Topics.for_notify(state.session, nil, tags.tasks)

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
              tasks: tags.tasks,
              topics: topics,
              topics_source: topics_source,
              answers: answers
            }
          })
        )

      state
    else
      state
    end
  end

  defp relay_reply(state, _data), do: state

  # Whether `session` is the conversation in use, the one Joseph's tools
  # answer, so that no other can speak for Joseph.
  defp in_use?(%Session{id: id}), do: match?(%Session{id: ^id}, Joseph.Sessions.coordinator())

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
    state = if event == "turn_started", do: confirm_by_prompt(state, data), else: state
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

      true ->
        reply(:ok, state)
    end
  end

  # A session that has closed takes almost nothing more from its agent's
  # hooks, which anyone holding its token can still send: no ID of its
  # own, which picks the transcript that readers of the task's log are
  # shown, no notification, no change of status. A turn that ends stops
  # the agent. A task done in one turn completes inside it, and its
  # harness may say what it ran with only in the hook that ends that
  # turn, so a task that completed, failed or was cancelled in the middle
  # of a turn still records that, from the first such signal only. An
  # archived one does not, and nor does a conversation of Joseph's that
  # has ended, whose agent may still be finishing a turn.
  defp closed_signal(state, event, data) do
    cond do
      event not in @signals ->
        reply({:error, {:unknown_signal, event}}, state)

      event in ["turn_ended", "turn_failed"] ->
        reply(:ok, state |> final_turn(data) |> stop_harness())

      true ->
        reply(:ok, state)
    end
  end

  # The signal that ends the turn a task closed in says, once, what it ran
  # with. Its transcript is the one the harness finds by the session's own
  # ID, never one a hook names.
  defp final_turn(%{final_turn: :pending} = state, data) do
    state = %{state | final_turn: :taken}
    data = if is_map(data), do: Map.delete(data, "transcript_path"), else: %{}
    if last_turn?(state.session), do: note_in_use(state, data), else: state
  end

  defp final_turn(state, _data), do: state

  defp last_turn?(%Session{kind: "coordinator"}), do: false
  defp last_turn?(%Session{status: status}), do: status in ~w(completed failed cancelled)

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
  # A conversation of Joseph's that has ended keeps its log as it ended,
  # so what its agent ran with is not looked for again.
  defp note_in_use(%{session: %Session{kind: "coordinator"} = session} = state, _data)
       when session.status in @closed,
       do: state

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
    turn_began = find_turn_start(id, nil)

    case turn_began do
      # No input was ever delivered (the search above reads every input
      # event, so this is certain): the turn answered the opening message.
      nil ->
        true

      # The server's automatic sorting into topics asks for no answer, and
      # what Joseph writes after filing is not for the user. A message the
      # user types in during that turn begins a turn of its own.
      {seq, _type, sender, payload} ->
        (sender == "server" and Joseph.Topics.Backfill.backfill_body?(payload["body"])) or
          answered?(id, seq, sender)
    end
  end

  defp answered?(id, seq, sender) do
    answers =
      if sender == "user",
        do: ["user_notified", "reacted_to_user"],
        else: ["user_notified"]

    Repo.exists?(
      from e in Event,
        where: e.session_id == ^id and e.type in ^answers and e.seq > ^seq
    )
  end

  # The latest event that begins a turn, found by reading the input events
  # newest first in pages until one qualifies, so any number of mid-turn
  # inputs (each report writes two) cannot push the start out of view.
  defp find_turn_start(id, before) do
    rows =
      Repo.all(
        from e in Event,
          where: e.session_id == ^id and e.type in ["input_delivered", "input_sent"],
          where: e.seq < ^(before || 9_223_372_036_854_775_807),
          order_by: [desc: e.seq],
          limit: 50,
          select: {e.seq, e.type, e.sender, e.payload}
      )

    case Enum.find(rows, fn {_seq, type, sender, payload} ->
           turn_start?(type, sender, payload)
         end) do
      nil when length(rows) < 50 -> nil
      nil -> find_turn_start(id, rows |> List.last() |> elem(0))
      found -> found
    end
  end

  # Whether an input event begins a turn, for `said_enough?/1`. An input
  # the agent took up while idle (`input_delivered` with no `reason`) does.
  # So does a message from the user typed in during a turn (`input_sent`),
  # since it asks for an answer of its own. A report, a reminder or any
  # other message from the server or a session that arrives mid-turn
  # does not: what Joseph told the user before it came is still what the
  # user was told in this turn, and counting it as a new start made the
  # closing text of the turn repeat a message already sent.
  defp turn_start?("input_delivered", _sender, payload), do: payload["reason"] == nil

  defp turn_start?("input_sent", sender, payload),
    do: sender == "user" and payload["reason"] == nil

  defp turn_start?(_type, _sender, _payload), do: false

  ## A worker that stops without a report

  @nudge """
  This message is from the Joseph server, not from the user and not from Joseph, the agent \
  that gave you your task. Your turn \
  ended, but you did not report through the joseph tools, so nobody has seen what you wrote: \
  nobody reads this terminal. Do one of these now:
  - If you asked a question or need a decision, call request_input with the whole question.
  - If the work is done, call complete_task, with the result itself in outcome: the answer, \
  figures, findings or links, not an account of what you did.
  - If you wait for something that is not a person, such as a job that runs for hours, call \
  report_waiting with what it is and in how many minutes you look again.
  - If you cannot finish, call fail_task with the reason.
  - If you stopped by mistake and there is more to do, carry on, and end with one of the above.
  You will not be reminded again. If this turn also ends without one of those calls, what \
  you wrote last is passed upstream as it is.\
  """

  # How much of a worker's last message goes into an event and a report.
  # The end is kept, since that is where a question usually is.
  @last_message_limit 4_000

  @wait_over """
  This message is from the Joseph server, not from the user and not from Joseph, the agent \
  that gave you your task. The time you gave report_waiting is up. Look now at what you \
  wait for:
  - If it has happened, carry on, and end the turn with complete_task, fail_task or \
  request_input.
  - If it is still under way, call report_waiting again with a new time.
  - If it has gone wrong or stopped, put it right, or say so: call request_input if a person \
  has to decide something, or fail_task if you cannot finish.\
  """

  @doc "The message a worker gets when the time it gave for a wait is up."
  def wait_over_message, do: @wait_over

  @doc "The message a worker gets when its turn ended without a report."
  def nudge, do: @nudge

  # A worker's turn has just ended and left it idle, so it neither asked
  # for input nor finished, and no input was waiting for it. The check is
  # put off for a moment: a reply that was typed in while the turn was
  # ending starts the next turn straight away, and that is no stop.
  #
  # A worker that has sent a peer a message with `expects_reply` and has
  # not had the reply has not stopped: it waits, with `attention:
  # awaiting_peer`, and the reply starts its next turn
  # (`Joseph.Messages.awaiting_reply?/1`). Nor has one that said in this
  # turn that it waits for something else (`report_waiting`), until the
  # time it gave, which may be over by now. That wait goes first of the
  # two, since it has an end of the worker's own.
  defp watch_unreported_stop(%{session: %Session{kind: "worker", status: "idle"}} = state, data) do
    rest(state, fn -> Harness.last_message(state.session, data) end)
  end

  defp watch_unreported_stop(state, _data), do: state

  defp rest(state, last_message) do
    wait = declared_wait(state)

    cond do
      wait != nil -> rest_or_wake(state, wait, DateTime.utc_now())
      Joseph.Messages.awaiting_reply?(state.session.id) -> set_attention!(state, "awaiting_peer")
      true -> schedule_stop_check(state, last_message.())
    end
  end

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
  # someone sends the worker another message. The worker's last message is
  # text the harness hands over, like a screen, so it is masked, then
  # shortened, before it is written or sent.
  defp unreported_stop(
         %{session: %Session{kind: "worker", status: "idle"}, status_seq: status_seq} = state,
         status_seq,
         text
       ) do
    text = text |> masked() |> clip()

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
        queue_input!(state, changeset, %{}, nil)
      end)

    state
  end

  defp report_stop(state, text, stops) do
    # Written masked, but one written before that was not.
    earlier =
      stops
      |> Enum.map(& &1["last_message"])
      |> Enum.reject(&(&1 in [nil, text]))
      |> List.last()
      |> masked()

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
  # A wait the worker declared since then allows a new reminder and report,
  # as a message does: what it says of its own accord is a report, and a
  # stop after it is news.
  defp stops_since_input(state) do
    began = max(last_input_seq(state), last_seq(state, "wait_declared"))
    since(state, "stopped_without_report", began)
  end

  ## A worker that waits for something other than a person

  # The wait the worker declared last (`wait_declared`), as `%{reason: text,
  # until: time}`, or `nil`. It covers the rest that follows the turn it was
  # declared in, and no later turn: what a turn that a job in the background
  # started ends with may be a question, so without a new wait it is a stop
  # like any other. Input from anybody but the server ends it as well, and so
  # does a question of the worker's own, a failed turn or the server's word
  # that the time is up. A turn goes on after a permission request, so the
  # way back from `waiting_input` begins none.
  defp declared_wait(state) do
    latest =
      Repo.one(
        from e in Event,
          where: e.session_id == ^state.session.id and e.seq > ^last_input_seq(state),
          where:
            e.type in ["wait_declared", "wait_over", "input_requested", "turn_failed"] or
              (e.type == "status_changed" and
                 fragment("json_extract(?, '$.to')", e.payload) == "running" and
                 fragment("json_extract(?, '$.from')", e.payload) != "waiting_input"),
          order_by: [desc: e.seq],
          limit: 1
      )

    with %Event{type: "wait_declared"} = event <- latest,
         do: Sessions.wait(event),
         else: (_ -> nil)
  end

  # A worker at rest with `wait` in force is marked, and one whose time is
  # up is told to look again.
  defp rest_or_wake(state, wait, now) do
    if DateTime.after?(wait.until, now),
      do: rest_waiting(state),
      else: state |> wake_waiting(wait) |> maybe_deliver()
  end

  # Marks a worker at rest as waiting. The event is what has the pages look
  # again. A message that may not have arrived stays in sight.
  defp rest_waiting(%{session: %Session{status: "idle", attention: attention}} = state)
       when attention not in ["waiting", "message_unconfirmed", "message_waiting"] do
    {_event, state} =
      transact(state, fn state ->
        state |> set_attention!("waiting") |> insert_event!(%{type: "wait_started", payload: %{}})
      end)

    state
  end

  defp rest_waiting(state), do: state

  # A worker can say again and again that it waits, and nobody hears of it.
  # So once it has waited for a day in all since it was last reported so,
  # the session upstream is told, and may leave it at that. Time in which it
  # worked does not count.
  @long_wait 24 * 60 * 60

  defp tell_of_long_wait(state, wait, now) do
    waited = waited(state, now)

    if waited < @long_wait do
      state
    else
      payload = %{reason: wait.reason, until: wait.until, hours: div(waited, 3600)}

      {event, state} =
        transact(state, &insert_event!(&1, %{type: "still_waiting", payload: payload}))

      Joseph.Tasks.report_still_waiting(state.session, payload, event.seq)
      state
    end
  end

  # The seconds the worker has been at rest with a wait since the last
  # `still_waiting`, up to `now`.
  defp waited(state, now) do
    last = last_seq(state, "still_waiting")

    {sum, since} =
      Repo.all(
        from e in Event,
          where:
            e.session_id == ^state.session.id and e.seq >= ^last and
              e.type in ["still_waiting", "wait_started", "status_changed"],
          order_by: e.seq,
          select: {e.type, e.inserted_at}
      )
      |> Enum.reduce({0, nil}, fn
        {"status_changed", _at}, {sum, nil} -> {sum, nil}
        {"status_changed", at}, {sum, since} -> {sum + DateTime.diff(at, since), nil}
        {_waits, at}, {sum, since} -> {sum, since || at}
      end)

    if since, do: sum + DateTime.diff(now, since), else: sum
  end

  defp wake_waiting(state, wait) do
    changeset =
      Input.changeset(state.session.id, state.next_input_seq, %{
        sender: "server",
        body: @wait_over
      })

    {_input, state} =
      transact(state, fn state ->
        {_event, state} =
          state
          |> set_attention!(nil)
          |> insert_event!(%{type: "wait_over", payload: %{until: wait.until}})

        queue_input!(state, changeset, %{}, nil)
      end)

    state
  end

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

    # A task stopped by a usage limit waits for the reset and is then told
    # to carry on, once for each message from someone other than the
    # server: one that fails again after that is reported as any other.
    limit? =
      state.session.kind != "coordinator" and Joseph.Tasks.Resets.limit_error?(failure.error)

    wait? = limit? and not Enum.any?(earlier, &(&1["action"] == "waiting"))
    report? = not wait? and not Enum.any?(earlier, &(&1["action"] == "reported"))
    reset = if limit?, do: Joseph.Tasks.Resets.from_text(failure.message)

    # A task that was let go after a reset and is stopped by the limit
    # again shows that the reset the harness's other tasks wait for has
    # not come. They are moved while this one still counts as busy, so
    # that none of them is let go in between.
    if limit? and (not wait? or state.session.wait_released_at != nil) do
      %Session{harness: harness, model_in_use: in_use, model: model} = state.session
      Joseph.Tasks.Resets.put_off(harness, in_use || model, reset, failure.message)
    end

    payload = %{
      action:
        cond do
          wait? -> "waiting"
          report? -> "reported"
          true -> "noted"
        end,
      error: failure.error,
      message: failure.message |> masked() |> clip()
    }

    {event, state} =
      transact(state, fn state ->
        {_session, state} = change_status!(state, "idle", %{reason: "turn_failed"})

        state =
          cond do
            wait? -> put_wait!(state, state.session.harness, nil)
            state.session.attention == "message_unconfirmed" -> state
            true -> set_attention!(state, "turn_failed")
          end

        insert_event!(state, %{type: "turn_failed", payload: payload})
      end)

    Joseph.Usage.turn_failed(state.session.harness, failure.error)

    state =
      cond do
        wait? ->
          # A time the error's text does not give is worked out from the
          # usage figures, away from this process.
          case reset do
            nil ->
              Joseph.Tasks.Resets.kick()
              state

            at ->
              wait_until(
                state,
                DateTime.add(at, Joseph.Tasks.Resets.setting(:margin), :millisecond),
                "error"
              )
          end

        report? ->
          report_turn_failed(state, payload, event.seq, %{
            retried: Enum.any?(earlier, &(&1["action"] == "waiting")) || nil
          })

        true ->
          state
      end

    maybe_deliver(state)
  end

  defp report_turn_failed(state, payload, seq, more) do
    times = count_events(state, "turn_failed", ["reported", "waiting"])

    Joseph.Tasks.report_turn_failed(
      state.session,
      payload |> Map.take([:error, :message]) |> Map.put(:times, times) |> Map.merge(more),
      seq
    )

    state
  end

  # Sets, or moves, the time a waiting task is tried again. The session
  # upstream hears of the wait when its time is first known, and again
  # when the time moves by more than `@retold`, so that what it told the
  # user does not stay wrong by days.
  defp wait_until(state, at, basis) do
    at = %{at | microsecond: {elem(at.microsecond, 0), 6}}
    known = state.session.wait_until

    if known && DateTime.compare(known, at) == :eq,
      do: state,
      else: move_wait(state, at, basis)
  end

  defp move_wait(state, at, basis) do
    known = state.session.wait_until
    first? = known == nil
    harness = state.session.wait_for
    # Against the time last reported, so that small moves add up.
    told = if not first?, do: last_told(state)
    tell? = told == nil or abs(DateTime.diff(at, told)) > @retold

    {event, state} =
      transact(state, fn state ->
        state
        |> put_wait!(harness, at)
        |> insert_event!(%{
          type: "limit_wait",
          payload: %{
            action: if(first?, do: "waiting", else: "moved"),
            harness: harness,
            until: DateTime.to_iso8601(at),
            basis: basis,
            told: tell?
          }
        })
      end)

    failed = tell? && state.session.status == "idle" && last_turn_failed(state)

    if failed do
      # A report has a key of its own, from the event it is about.
      seq = if first?, do: failed.seq, else: event.seq

      report_turn_failed(state, atom_keys(failed.payload), seq, %{
        waits_for: harness,
        resumes_at: DateTime.to_iso8601(at),
        basis: basis,
        moved: not first? || nil
      })
    else
      state
    end
  end

  # Ends the wait because the limit has reset. An idle task is told to
  # carry on, in the transaction that ends its wait, so that a failure in
  # between cannot leave it with neither. From now until its turn is over
  # the task counts as busy with the new allowance.
  defp resume_after_reset(state) do
    {_result, state} =
      transact(state, fn state ->
        session =
          state.session
          |> Ecto.Changeset.change(
            wait_for: nil,
            wait_until: nil,
            wait_released_at: DateTime.utc_now()
          )
          |> Repo.update!()

        {_event, state} =
          insert_event!(%{state | session: session}, %{type: "limit_resumed", payload: %{}})

        if session.status == "queued" do
          {nil, state}
        else
          changeset =
            Input.changeset(session.id, state.next_input_seq, %{
              sender: "server",
              body: @carry_on,
              idempotency_key: "limit_resume:#{state.status_seq}"
            })

          queue_input!(state, changeset, %{}, nil)
        end
      end)

    if state.session.status == "queued" do
      Joseph.Tasks.Dispatcher.kick()
      state
    else
      maybe_deliver(state)
    end
  end

  # An idle task whose word to carry on was cancelled, with no other
  # message to work on, has no turn coming, so it no longer counts as busy
  # with the new allowance.
  defp rest_without_carry_on(state, %Input{
         sender: "server",
         idempotency_key: "limit_resume:" <> _
       }) do
    session = state.session

    if session.status == "idle" and session.wait_released_at != nil and
         not Repo.exists?(queued_inputs(session.id)) do
      session = session |> Ecto.Changeset.change(wait_released_at: nil) |> Repo.update!()
      Joseph.Tasks.Resets.kick()
      %{state | session: session}
    else
      state
    end
  end

  defp rest_without_carry_on(state, _input), do: state

  defp same_time?(nil, nil), do: true
  defp same_time?(%DateTime{} = one, %DateTime{} = other), do: DateTime.compare(one, other) == :eq
  defp same_time?(_one, _other), do: false

  # Takes back the word to carry on that the agent has not been given.
  defp drop_carry_on(state, sender) do
    held =
      Repo.all(
        from i in queued_inputs(state.session.id),
          where: i.sender == "server" and like(i.idempotency_key, "limit_resume:%")
      )

    Enum.reduce(held, state, fn input, state ->
      {_input, state} =
        transact(state, &cancel_input!(&1, input, %{sender: sender, reason: "superseded"}))

      state
    end)
  end

  # The time in the last record of the wait that was reported upstream.
  defp last_told(state) do
    until =
      Repo.one(
        from e in Event,
          where: e.session_id == ^state.session.id and e.type == "limit_wait",
          where: fragment("json_extract(?, '$.told')", e.payload) == 1,
          order_by: [desc: e.seq],
          limit: 1,
          select: fragment("json_extract(?, '$.until')", e.payload)
      )

    with true <- is_binary(until), {:ok, at, _offset} <- DateTime.from_iso8601(until), do: at
  end

  defp last_turn_failed(state) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^state.session.id and e.type == "turn_failed",
        order_by: [desc: e.seq],
        limit: 1
    )
  end

  defp atom_keys(payload), do: %{error: payload["error"], message: payload["message"]}

  defp end_wait(state, type, payload, attention \\ nil) do
    {_event, state} =
      transact(state, fn state ->
        state = put_wait!(state, nil, nil)
        state = if attention, do: set_attention!(state, attention), else: state
        insert_event!(state, %{type: type, payload: payload})
      end)

    state
  end

  defp put_wait!(state, harness, at) do
    session =
      state.session |> Ecto.Changeset.change(wait_for: harness, wait_until: at) |> Repo.update!()

    %{state | session: session}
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
      message: masked(waiting.message),
      screen: screen_tail(state.session)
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
  defp since_input(state, type), do: since(state, type, last_input_seq(state))

  defp since(state, type, began) do
    Repo.all(
      from e in Event,
        where: e.session_id == ^state.session.id and e.type == ^type and e.seq > ^began,
        order_by: e.seq,
        select: e.payload
    )
  end

  # The event with which the session last got a message from someone other
  # than the server, or 0. An `input_delivered` written at the end of a turn
  # repeats an `input_sent`, so it is no new message.
  defp last_input_seq(state) do
    Repo.all(
      from e in Event,
        where:
          e.session_id == ^state.session.id and e.type in ["input_delivered", "input_sent"] and
            e.sender != "server",
        order_by: [desc: e.seq],
        limit: 50,
        select: {e.seq, e.payload}
    )
    |> Enum.find_value(0, fn {seq, payload} ->
      if payload["reason"] != "turn_ended", do: seq
    end)
  end

  defp last_seq(state, type) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^state.session.id and e.type == ^type,
        select: max(e.seq)
    ) || 0
  end

  defp count_events(state, type, action) do
    Repo.all(
      from e in Event,
        where: e.session_id == ^state.session.id and e.type == ^type,
        select: e.payload
    )
    |> Enum.count(&(&1["action"] in List.wrap(action)))
  end

  # The end of the agent's screen for a report upstream, which reaches
  # Joseph's context and stays in this log. `Harness.screen_tail/1` masks
  # the whole screen as `read_task_log` masks it (`Joseph.Secrets`,
  # withheld when it cannot be checked), and only then cuts it to its last
  # lines, and it is shortened only after that, so that no cut leaves part
  # of a secret the whole would have matched.
  defp screen_tail(session), do: session |> Harness.screen_tail() |> clip()

  defp masked(text) when is_binary(text), do: Joseph.Secrets.masked(text)
  defp masked(other), do: other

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
      screen: if(report?, do: screen_tail(state.session))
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

          queue_input!(state, changeset, %{}, nil)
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
  # and the answer comes back as a `:workspace_prepared` message. A task
  # branch's worktree must still be there with the branch this task asked
  # for checked out, which a task that worked there before may have
  # changed while this one waited. Any other session is launched at once.
  #
  # Whether the task runs in the sandbox is settled first, and a task
  # that must and cannot is refused before anything is done to a
  # checkout for it.
  defp prepare_and_launch(state) do
    case sandbox_ready(state) do
      {:ok, state} -> prepare_workspace(state)
      {:error, reason} -> harness_failed(state, reason)
    end
  end

  defp sandbox_ready(state) do
    with {:ok, state} <- sandbox_mode(state),
         %Session{sandbox: true} = session <- state.session,
         {:ok, adapter} <- Harness.fetch(session.harness),
         :ok <- Joseph.Sandbox.check(session, adapter) do
      {:ok, state}
    else
      %Session{} -> {:ok, state}
      # A harness the server does not know is `launch/1`'s to report.
      :error -> {:ok, state}
      {:error, {:sandbox, _why} = reason} -> {:error, reason}
      {:error, reason} -> {:error, {:sandbox, reason}}
    end
  end

  defp prepare_workspace(state) do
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
      case Workspaces.worktree_branch(workspace, state.session.branch) do
        :ok -> launch(state)
        {:error, reason} -> workspace_failed(state, reason)
      end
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

    {_, state} =
      transact(state, fn state ->
        {_event, state} =
          insert_event!(state, %{type: "workspace_not_ready", payload: %{reason: text}})

        {lost, state} = lose_inputs!(state, "failed")
        {_session, state} = change_status!(state, "failed", %{reason: "workspace_not_ready"})
        {nil, owe_failure!(state, text, lost)}
      end)

    Endings.settle(state.session.id)
    state
  end

  # Starts the agent. The oldest queued input, if there is one, goes with
  # it as the brief; otherwise the session stays `starting` until the
  # harness signals that it is ready. Joseph's agent is always started with
  # the server's opening message, and what is queued follows.
  defp launch(state) do
    {:ok, adapter} = Harness.fetch(state.session.harness)
    brief = brief(state)

    # With no brief, a session may have something to be told first.
    prompt = (brief && brief.body) || Harness.opening(state.session)

    # An earlier try that ran out of time may have left the files of a
    # brief that has been cancelled since.
    with {:ok, state} <- sandbox_mode(state),
         :ok <- reconcile_attachments(state.session),
         {:ok, context} <- Harness.launch_context(state.session, adapter, delivering: brief) do
      case adapter.start(state.session, prompt, context) do
        {:ok, native_id} ->
          launched(state, native_id, brief)

        # The harness has made sure that no agent runs from this launch, and
        # the brief is still queued, so the next check on the agent
        # (`check_agent/1`) starts it again.
        {:error, :timeout} ->
          state = %{state | launch_held: true}
          if brief, do: note_held(state, brief, :terminal_timeout), else: state

        {:error, reason} ->
          harness_failed(state, reason)
      end
    else
      # A task that has to run in the sandbox and cannot is not started.
      {:error, {kind, _why} = reason} when kind in [:sandbox, :attachments] ->
        harness_failed(state, reason)
    end
  end

  # Settles, before an agent's first start, whether it runs in the sandbox
  # (`Joseph.Sandbox.decide/1`), and writes the answer on the session
  # before anything is started, so that the agent can only ever be resumed
  # the same way and the tasks' MCP socket knows it. The setting that
  # decided is kept with it, for the mark on the task's card, on a server
  # that has a sandbox: without one nothing is sandboxed and nothing is
  # marked.
  defp sandbox_mode(%{session: %Session{sandbox: true}} = state), do: {:ok, state}

  defp sandbox_mode(state) do
    case Joseph.Sandbox.decide(state.session) do
      {:ok, mode, rule} ->
        marked? = Joseph.Sandbox.command() != nil and state.session.kind != "coordinator"

        if mode == :on or marked? do
          {_session, state} =
            transact(state, fn state ->
              session =
                state.session
                |> Ecto.Changeset.change(sandbox: mode == :on, sandbox_rule: rule)
                |> Repo.update!()

              {session, %{state | session: session}}
            end)

          {:ok, state}
        else
          {:ok, state}
        end

      {:error, reason} ->
        {:error, {:sandbox, reason}}
    end
  end

  defp brief(%{session: %Session{kind: "coordinator"}}), do: nil
  defp brief(state), do: Repo.one(state.session.id |> queued_inputs() |> limit(1))

  defp launched(state, native_id, brief) do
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
              sandbox: session.sandbox
            }
          })

        if brief, do: deliver!(state, brief), else: {event, state}
      end)

    state
  end

  # A launch the server stopped in the middle of, or that ran out of time.
  # An agent that did start is taken over with the brief it was given,
  # never started a second time.
  defp resume_launch(state) do
    case Harness.last_launch(state.session) do
      {:ran, %{native_session_id: native_id, input_seq: seq}} when is_binary(native_id) ->
        brief =
          seq && Repo.one(from i in queued_inputs(state.session.id), where: i.seq == ^seq)

        state |> launched(native_id, brief) |> recover_status()

      # An agent runs, and nothing says what it was started with
      # (`Joseph.Harness.Tmux.last_launch/1`). It was given the oldest
      # input, if any, as its brief or not at all.
      {:ran, _nothing_known} ->
        adopted(state)

      # It had all the time a start has and did not come to its agent in the
      # sandbox, so it fails as it would have with the server up.
      {:error, {:sandbox, _why} = reason} ->
        harness_failed(state, reason)

      {:error, _reason} ->
        %{state | launch_held: true}

      :none ->
        prepare_and_launch(state)
    end
  end

  defp adopted(state) do
    brief = if state.session.kind != "coordinator", do: next_queued(state)
    if brief, do: set_input!(brief, "unconfirmed")
    to = if(brief || unconfirmed(state), do: "running", else: "idle")

    state |> launched(nil, nil) |> signal_status(to, "agent_adopted")
  end

  # Gives an input to an agent that is waiting for one. An agent whose
  # process has gone is resumed with the input as its next message. The
  # input is marked as delivered only after this has worked, so one the
  # agent never got is not recorded as if it had. A session without an
  # adapter is driven by its callers, who read the input from the log.
  #
  # An agent is resumed only where it was launched: a task branch's
  # worktree must still be there with the branch the task asked for, as at
  # launch (`prepare_and_launch/1`).
  defp hand_over(state, input) do
    session = state.session

    case Harness.fetch(session.harness) do
      {:ok, adapter} ->
        status = adapter.status(session)

        case if(status == :exited, do: :exited, else: given_at_launch(state, input) || status) do
          :given ->
            :ok

          # The launch that would have given it failed after a restart of the
          # server, as `resume_launch/1` has it for a first start.
          {:error, {:sandbox, _why}} = failed ->
            failed

          :exited ->
            workspace = Workspaces.get(session.workspace_id)

            # A sandboxed agent is resumed in the sandbox or not at all.
            with :ok <- workspace_check(Workspaces.worktree_branch(workspace, session.branch)),
                 :ok <- reconcile_attachments(session),
                 {:ok, context} <- Harness.launch_context(session, adapter, delivering: input),
                 do: adapter.resume(session, input.body, context)

          # Typing into a terminal that has just not answered would hold
          # this process up again.
          :unknown ->
            {:error, :timeout}

          _alive ->
            type_in(state, input, adapter, :send)
        end

      :error ->
        :ok
    end
  end

  defp workspace_check(:ok), do: :ok
  defp workspace_check({:error, reason}), do: {:workspace, reason}

  # After a restart: settles the permission requests that were open, then
  # does what the session's status needs.
  defp recover(state), do: state |> recover_permissions() |> recover_status()

  # The permission requests open when the server stopped, in a session in
  # any status that is not closed (one may be asked for while the session
  # is starting or idle). Whoever asked has gone, so the request cannot be
  # answered any more, except a prompt on the agent's screen (a request
  # with `"screen" => true`): the answer is typed there and nobody waits
  # for it, so it stays open, with the time it had left, unless the agent
  # has gone for certain (a check of it that failed does not count). A
  # session that was waiting only for those decisions, and has none left,
  # carries on; one that also waits for an answer to its own question
  # (`request_input`) keeps waiting.
  defp recover_permissions(%{session: session} = state) do
    requests = if Session.closed?(session), do: [], else: open_permission_requests(session.id)
    screen? = &match?(%{payload: %{"screen" => true}}, &1)
    gone? = requests != [] and agent_presence(session) == :gone
    {reopen, expire} = Enum.split_with(requests, &(not gone? and screen?.(&1)))
    state = Enum.reduce(reopen, state, &reopen_permission(&2, &1))

    carry_on? =
      state.session.status == "waiting_input" and expire != [] and reopen == [] and
        not question_open?(state)

    if expire == [] and not carry_on? do
      state
    else
      {_result, state} =
        transact(state, fn state ->
          state =
            Enum.reduce(expire, state, fn request, state ->
              reason = if screen?.(request), do: "harness_exited", else: "server_restarted"
              {_event, state} = insert_event!(state, expired_event(request.seq, reason))
              state
            end)

          if carry_on?,
            do: change_status!(state, "running", %{reason: "permission_expired"}),
            else: {nil, state}
        end)

      state
    end
  end

  # Finishes a launch that was cut short, and sees to an agent that should
  # be working and has gone, as after a reboot (`interrupted/1`).
  defp recover_status(%{session: %Session{status: status} = session} = state)
       when status in ["starting", "running"] do
    case Harness.fetch(session.harness) do
      {:ok, adapter} ->
        cond do
          status == "starting" and is_nil(session.native_session_id) ->
            resume_launch(state)

          adapter.status(session) == :exited ->
            interrupted(state)

          true ->
            state
        end

      :error ->
        state
    end
  end

  # A worker whose turn ended just before the server stopped: the check on
  # a stop without a report was lost with the process, so it is made
  # again. What the worker wrote last came with the signal and is gone. A
  # worker that waits, for a peer's reply or for something it named itself,
  # has not stopped, after a restart as before it.
  defp recover_status(%{session: %Session{status: "idle", kind: "worker"}} = state) do
    last =
      Repo.one(
        from e in Event,
          where: e.session_id == ^state.session.id,
          order_by: [desc: e.seq],
          limit: 1
      )

    case last do
      %Event{type: "status_changed", payload: %{"reason" => "turn_ended"}} ->
        rest(state, fn -> nil end)

      _ ->
        state
    end
  end

  defp recover_status(state), do: state

  # The status a session had before it was last archived. A session archived
  # before the log said so is taken to have completed.
  defp archived_from(session_id) do
    from =
      Repo.one(
        from e in Event,
          where: e.session_id == ^session_id and e.type == "status_changed",
          where: fragment("json_extract(?, '$.to')", e.payload) == "archived",
          order_by: [desc: e.seq],
          limit: 1,
          select: fragment("json_extract(?, '$.from')", e.payload)
      )

    if from in ~w(completed failed cancelled), do: from, else: "completed"
  end

  defp last_status_seq(session_id) do
    Repo.one(
      from e in Event,
        where: e.session_id == ^session_id and e.type == "status_changed",
        select: max(e.seq)
    )
  end

  # An answer of the user's is not sent a second time by the server: it goes
  # back to the user, who says whether it is (`Joseph.Needs`), or to nobody
  # when what it was about is over.
  defp requeue_sent(state) do
    case inputs_in(state, ["sent"]) do
      [] ->
        state

      inputs ->
        {_result, state} =
          transact(state, fn state ->
            Enum.map_reduce(inputs, state, fn input, state ->
              if Repo.exists?(Joseph.Needs.Answer.sent_as(input.session_id, input.seq)),
                do: undelivered!(state, input, "harness_exited"),
                else: requeue!(state, input)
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

        if permissions == %{} and state.session.status == "waiting_input" and
             not question_open?(state) do
          {_session, state} = change_status!(state, "running", %{reason: event.type})
          {event, state}
        else
          {event, state}
        end
      end)

    if waiting.from, do: GenServer.reply(waiting.from, answer)
    state
  end

  # A prompt on the agent's screen that the harness turned into a request
  # is answered there too; the hook that asked only waits for the answer.
  defp answer_on_screen(state, %{request: %{"screen" => true} = request}, decision) do
    decision = for {key, value} <- decision, into: %{}, do: {to_string(key), value}

    case Harness.answer_prompt(state.session, request, decision) do
      :ok ->
        :ok

      {:error, reason} = error ->
        Logger.warning(
          "A permission prompt could not be answered on screen (#{Joseph.Failure.name(reason)})"
        )

        error
    end
  end

  defp answer_on_screen(_state, _waiting, _decision), do: :ok

  # Refuses a prompt on the screen that nobody answered: `"refused"`;
  # `"not_found"` when the agent's own prompt shows, so the dialog has
  # gone; `"not_refused"` when the dialog cannot be told for certain to be
  # this request's, which the check of the screen then reports; `"gone"`
  # when the agent has gone for certain; `:retry` for a dialog that could
  # not be read (it may have been caught while it was drawn) or another
  # error, such as one of tmux's, while the agent may still be there
  # (`@refuse_tries` times at most, then `"not_refused"`); or `nil` for a
  # request that is not for the screen.
  @refuse_tries 10

  defp refuse_on_screen(state, %{request: %{"screen" => true}} = waiting) do
    case answer_on_screen(state, waiting, %{behavior: "deny"}) do
      :ok ->
        "refused"

      {:error, :no_prompt} ->
        "not_found"

      {:error, reason} when reason in [:unverifiable, :not_once] ->
        "not_refused"

      # A dialog that could not be read, which may be one caught while it
      # was drawn, or an error such as one of tmux's: tried again later,
      # unless the agent has gone for certain.
      {:error, reason} ->
        cond do
          reason != :other_dialog and agent_presence(state.session) == :gone -> "gone"
          Map.get(waiting, :tries, 0) < @refuse_tries -> :retry
          true -> "not_refused"
        end
    end
  end

  defp refuse_on_screen(_state, _waiting), do: nil

  defp refuse_retry, do: Application.get_env(:joseph, :permission_refuse_retry, 30_000)

  # Whether the session's agent is still there to answer a prompt:
  # `:alive`, `:gone`, or `:unknown` when the harness could not tell, as
  # when a check of its terminal failed.
  defp agent_presence(session) do
    case Harness.fetch(session.harness) do
      {:ok, adapter} ->
        case adapter.status(session) do
          :exited -> :gone
          :unknown -> :unknown
          _running -> :alive
        end

      :error ->
        :gone
    end
  end

  # A question asked again counts as the same when only its spacing and
  # line breaks differ. Rewording makes it a new question, which is passed
  # on as replacing the open one. `String.split/1` keeps a non-breaking
  # space inside a word, so the split is on every Unicode space separator
  # (`\p{Z}`) and the zero-width ones as well as on `\s`.
  @spacing ~r/[\s\p{Z}\x{200B}\x{2060}\x{FEFF}]+/u

  defp same_question?(open, question) when is_binary(open) and is_binary(question),
    do: words(open) == words(question)

  defp same_question?(open, question), do: open == question

  defp words(text), do: String.split(text, @spacing, trim: true)

  # Whether the session waits for an answer to a question it asked
  # (`request_input`): it asked one after it last went to `running`.
  # Closing a permission request, or a restart, must not end that wait.
  defp question_open?(%{session: session}), do: Sessions.open_question(session) != nil

  # Opens again, after a restart, a request for the screen that was open
  # when the server stopped, for the time it had left. Nobody waits for
  # its answer.
  defp reopen_permission(state, %{seq: seq, payload: payload, inserted_at: at}) do
    age = DateTime.diff(DateTime.utc_now(), at, :millisecond)

    timer =
      Process.send_after(self(), {:permission_timeout, seq}, max(permission_timeout() - age, 0))

    put_in(state.permissions[seq], %{from: nil, timer: timer, request: payload})
  end

  defp expire_permission(state, request, reason, screen \\ nil) do
    event = expired_event(request, reason)
    event = if screen, do: put_in(event.payload[:screen], screen), else: event
    close_permission(state, request, event, {:error, :expired})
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

    for %{type: "permission_requested", seq: seq} = event <- events, seq not in closed, do: event
  end

  defp permission_timeout do
    Application.get_env(:joseph, :permission_timeout, :timer.hours(24))
  end

  defp signal_status(state, to, reason) do
    {_session, state} = transact(state, &change_status!(&1, to, %{reason: reason}))
    maybe_deliver(state)
  end

  @attachments_failed "The files attached to a message could not be put in this task's sandbox, " <>
                        "so the task was stopped: the server's log says why."

  defp harness_failed(state, reason) do
    # A task that could not be sandboxed says why in words, for the user,
    # and so does one whose attachments could not be put in its sandbox.
    {text, report} =
      case reason do
        {:sandbox, why} -> {Joseph.Sandbox.explain(why), Joseph.Sandbox.explain(why)}
        {:attachments, _why} -> {@attachments_failed, @attachments_failed}
        {:memory, text} -> {text, text}
        _ -> {inspect(reason), "harness_error: #{inspect(reason)}"}
      end

    {_, state} =
      transact(state, fn state ->
        {_event, state} =
          insert_event!(state, %{type: "harness_error", payload: %{reason: text}})

        if Session.transition_allowed?(state.session.status, "failed") do
          {lost, state} = lose_inputs!(state, "failed")
          {_session, state} = change_status!(state, "failed", %{reason: "harness_error"})
          {nil, owe_failure!(state, report, lost)}
        else
          {nil, state}
        end
      end)

    state = stop_harness(state)
    Endings.settle(state.session.id)
    state
  end

  defp stop_harness(state) do
    state = expire_permissions(state, "harness_stopped")
    {_result, state} = stop_agent(state)
    state
  end

  # Stops the agent through its harness, which says whether it has gone
  # for certain, and returns that with the state. One that may still run
  # is logged, and the log says so (`harness_stop_failed`) unless it is a
  # conversation of Joseph's that has ended, whose log takes nothing more.
  defp stop_agent(state) do
    session = state.session

    result =
      case Harness.fetch(session.harness) do
        {:ok, adapter} -> adapter.stop(session)
        :error -> :ok
      end

    case result do
      :ok ->
        {:ok, state}

      {:error, reason} ->
        Logger.warning(
          "Could not stop the agent of #{session.id}: #{Joseph.Failure.name(reason)}"
        )

        if session.kind == "coordinator" and Session.closed?(session) do
          {{:error, reason}, state}
        else
          event = %{type: "harness_stop_failed", payload: %{reason: inspect(reason)}}
          {_event, state} = transact(state, &insert_event!(&1, event))
          {{:error, reason}, state}
        end
    end
  end

  defp cancel!(state, meta) do
    {session, state} =
      transact(state, fn state ->
        inputs = state |> outstanding() |> Enum.map(&Sessions.known/1)

        state =
          Enum.reduce(inputs, state, fn input, state ->
            {_input, state} = cancel_input!(state, input, meta)
            state
          end)

        {session, state} = change_status!(state, "cancelled", meta)

        # Whoever cancels knows what goes with it. Anyone else who had
        # input waiting is told.
        Endings.record!(session, lost: inputs, except: meta[:sender])
        {session, state}
      end)

    Endings.settle(session.id)
    reply({:ok, session}, state)
  end

  # Writes the event that ends the task, with the widget requests it left,
  # and what is owed about it from now on, in the transaction that closed
  # it.
  defp end!(state, nil, lost) do
    if Session.closed?(state.session), do: Endings.record!(state.session, lost: lost)
    state
  end

  defp end!(state, ending, lost) do
    payload = Joseph.Tasks.with_widgets(ending.payload, state.session)

    {_event, state} =
      insert_event!(state, %{type: ending.type, sender: ending.sender, payload: payload})

    Endings.record!(state.session,
      report: {ending.type, payload},
      artefacts: ending.artefacts,
      lost: lost
    )

    state
  end

  # The same for a failure the agent could not report itself, whose own
  # event has been written.
  defp owe_failure!(state, reason, lost) do
    payload = Joseph.Tasks.with_widgets(%{reason: reason}, state.session)
    Endings.record!(state.session, report: {"task_failed", payload}, lost: lost)
    state
  end

  # The files written for the harness go when a session is archived. What
  # it worked in is kept for the grace period: see `Joseph.Sessions.Cleanup`.
  defp remove_runtime(state) do
    File.rm_rf(Path.join(Joseph.Paths.get(:runtime), state.session.id))
    state
  end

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

    # The topics a message of Joseph's conversation is filed under are
    # written with the event that files it (see `Joseph.Topics`).
    if state.session.kind == "coordinator", do: Joseph.Topics.project(event)

    # So is the row of the "Needs you" list that an event adds or settles.
    Joseph.Needs.project(event, state.session)

    {event,
     %{
       state
       | next_seq: event.seq + 1,
         pending: [event | state.pending],
         last_event_at: DateTime.utc_now()
     }}
  end

  # Whatever the session needed looking at for belongs to the status it
  # is leaving, except that an input still waits for a choice.
  defp kept_attention(state, to) do
    input = if to not in Session.closed_statuses(), do: unconfirmed(state)
    if input && told(state, input), do: "message_unconfirmed"
  end

  defp change_status!(state, to, meta) do
    from = state.session.status
    now = DateTime.utc_now()

    # The start and the end are each written once: `starting` is only
    # reached from `queued`, and a closed session only goes on to `archived`
    # and back. An unarchived session keeps its end and loses its archive time.
    changes =
      cond do
        to == "archived" -> %{archived_at: now}
        from == "archived" -> %{archived_at: nil}
        to == "starting" -> %{started_at: state.session.started_at || now}
        to in ~w(completed failed cancelled) -> %{ended_at: state.session.ended_at || now}
        true -> %{}
      end

    changeset =
      Ecto.Changeset.change(
        state.session,
        # A task that changes status no longer waits for a limit to reset,
        # and one that was let go after a reset is at rest again when its
        # turn is over.
        Map.merge(changes, %{
          status: to,
          attention: kept_attention(state, to),
          wait_for: nil,
          wait_until: nil,
          wait_released_at:
            if(to != "idle" and to not in Session.closed_statuses(),
              do: state.session.wait_released_at
            )
        })
      )

    session = Repo.update!(changeset)

    # A new archive starts a new grace period for the files, unless they
    # are gone already.
    session = if to == "archived", do: Joseph.Sessions.Cleanup.on_archive(session), else: session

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

    state =
      if to in ~w(completed failed cancelled),
        do: state |> settle_reminders!() |> await_final_turn(from),
        else: state

    {session, state}
  end

  # A reminder to write a progress note is not among the inputs a session
  # has to have read before it closes, so closing settles it: one typed in
  # has reached the agent, and one still queued never will.
  defp settle_reminders!(state) do
    state
    |> inputs_in(Input.outstanding_states())
    |> Enum.filter(&progress_reminder?/1)
    |> Enum.reduce(state, fn
      %Input{state: "sent"} = input, state ->
        state |> mark_delivered!(input, %{reason: "session_closed"}) |> elem(1)

      input, state ->
        state |> cancel_input!(input, %{reason: "session_closed"}) |> elem(1)
    end)
  end

  # A session that closes in the middle of a turn, as a task that completes
  # does, has the signal that ends that turn still to come.
  defp await_final_turn(state, from) when from in ~w(starting running waiting_input),
    do: %{state | final_turn: :pending}

  defp await_final_turn(state, _from), do: state

  # An input the agent may have is `dropped`: that it was cancelled before
  # the agent had it is not known. The terminal is left as it is.
  defp cancel_input!(state, input, meta) do
    to = if Sessions.known(input).state == "unconfirmed", do: "dropped", else: "cancelled"
    input = input |> Ecto.Changeset.change(state: to) |> Repo.update!()

    {_event, state} =
      state
      |> moved_on()
      |> insert_event!(%{
        type: "input_" <> to,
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
      order_by: [desc: i.carried_over, asc: i.seq]
  end

  defp max_seq(schema, session_id) do
    Repo.one(from r in schema, where: r.session_id == ^session_id, select: max(r.seq)) || 0
  end
end
