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
  """

  use GenServer, restart: :transient

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Input, Session}

  # Statuses in which the agent is waiting and the next input can be delivered.
  @ready ~w(idle waiting_input)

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
          pending: []
        }

        {:ok, state, {:continue, :deliver}}
    end
  end

  @impl true
  def handle_continue(:deliver, state), do: {:noreply, maybe_deliver(state)}

  @impl true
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

      true ->
        {session, state} = transact(state, &change_status!(&1, to, meta))
        reply({:ok, session}, maybe_deliver(state))
    end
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
        {input, state} =
          transact(state, fn state ->
            input = Repo.insert!(changeset)

            {_event, state} =
              insert_event!(state, %{
                type: "input_queued",
                sender: input.sender,
                device: input.device,
                chain_id: attrs[:chain_id],
                hop: attrs[:hop],
                payload: %{
                  input_seq: input.seq,
                  body: input.body,
                  idempotency_key: input.idempotency_key
                }
              })

            {input, %{state | next_input_seq: input.seq + 1}}
          end)

        reply({:ok, input}, maybe_deliver(state))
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
        {session, state} =
          transact(state, fn state ->
            state =
              state.session.id
              |> queued_inputs()
              |> Repo.all()
              |> Enum.reduce(state, fn input, state ->
                {_input, state} = cancel_input!(state, input, meta)
                state
              end)

            change_status!(state, "cancelled", meta)
          end)

        reply({:ok, session}, state)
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
        reply({:ok, session}, state)
    end
  end

  # An archived session has nothing left to do, so its process stops.
  defp reply(reply, %{session: %Session{status: "archived"}} = state) do
    {:stop, :normal, reply, state}
  end

  defp reply(reply, state), do: {:reply, reply, state}

  # Delivers the oldest queued input if the agent is waiting for one. The
  # session goes to `running`, so the next input waits for this turn to end.
  defp maybe_deliver(%{session: %Session{status: status}} = state) when status in @ready do
    case Repo.one(state.session.id |> queued_inputs() |> limit(1)) do
      nil ->
        state

      input ->
        {_session, state} =
          transact(state, fn state ->
            input = input |> Ecto.Changeset.change(state: "delivered") |> Repo.update!()

            {_event, state} =
              insert_event!(state, %{
                type: "input_delivered",
                sender: input.sender,
                device: input.device,
                payload: %{input_seq: input.seq, body: input.body}
              })

            change_status!(state, "running", %{reason: "input_delivered"})
          end)

        state
    end
  end

  defp maybe_deliver(state), do: state

  # Runs `fun` in a transaction. `fun` takes the state and returns
  # `{result, state}`. Events inserted on the way are broadcast, in order,
  # once the transaction has committed.
  defp transact(state, fun) do
    {:ok, {result, state}} = Repo.transaction(fn -> fun.(state) end)
    state.pending |> Enum.reverse() |> Enum.each(&Sessions.broadcast/1)
    {result, %{state | pending: []}}
  end

  defp insert_event!(state, attrs) do
    event = state.session.id |> Event.changeset(state.next_seq, attrs) |> Repo.insert!()
    {event, %{state | next_seq: event.seq + 1, pending: [event | state.pending]}}
  end

  defp change_status!(state, to, meta) do
    from = state.session.status
    changes = if to == "archived", do: %{archived_at: DateTime.utc_now()}, else: %{}

    session =
      state.session
      |> Ecto.Changeset.change(Map.put(changes, :status, to))
      |> Repo.update!()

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

    {session, state}
  end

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
