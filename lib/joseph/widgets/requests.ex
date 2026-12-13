defmodule Joseph.Widgets.Requests do
  @moduledoc """
  Requests from tasks to change a widget (phase 2 of
  `docs/widgets-plan.md`). Tasks never write widgets: they ask, and Joseph
  decides.

  A task asks with the `request_widget_change` tool, or with
  `widget_requests` in `complete_task`. A request names the widget and the
  operation (`create`, `update`, `delete`, `set_data`, `append_data` or
  `remove_data`) with the fields that operation takes, and may give a
  `reason` and a `key`. `check/1` checks it when it is made, with every
  check the write itself would make (`Joseph.Widgets`' `dry_run`), so the
  task hears at once what is wrong. One that passes is recorded as a
  `widget_requested` event in the task's own log, which holds the request
  and is the only copy of its data, and gets an id, `<task id>.<random>`.

  Joseph hears of a request in a `widget_request` report, which holds a
  summary (`summary/1`) and never the data, or, for those in
  `complete_task`, in the `task_completed` report's `widget_requests`
  (`for_report/1`). It calls `apply_widget_request`, which is `decide/5`:
  the stored request is applied as it is, applied with Joseph's edits, or
  rejected, and the decision is a `widget_request_decided` event in the
  task's log. A change is also a `widget_changed` event in Joseph's log,
  with the request and the task, never the data; a rejection is a
  `widget_request_decided` event there. A request is decided once, under a
  lock of its own, so two calls at once cannot both apply it.

  Limits (`Joseph.Widgets.limits/0`): `max_request_bytes` (256 KB) for
  one request as JSON, `max_requests_per_minute` (10) for each task,
  counted from its log in its session's process so that calls made at once
  cannot pass it, and `write_interval` (a second) between writes to one
  widget that come from a task. A request that holds anything
  `Joseph.Transcript.redact/1` would change is refused, as Joseph's own
  writes are. A task repeating a request (the same `key`, or with no key
  the same request) gets the first one back and nothing new is recorded.

  A widget's feeder (phase 3). Joseph may name a schedule in a widget's
  `fed_by`, which no task can set. A `set_data` or `append_data` request
  from a task that schedule fired is then applied at once, without Joseph,
  when every one of these holds (`feeder/1`, and `fed_by` checked again
  under the widgets lock as the write is made, with `only_if`):

    * the request is made in the task's own process (`while_open/2`), so
      the task has not closed
    * the task is a worker whose `origin`, which only the scheduler sets,
      is `schedule/<id>`
    * that schedule exists, starts a new session and is not paused
    * the task is the schedule's latest run (`last_session_id` in its
      `Joseph.Schedules.State`), not an older one still running
    * the widget's `fed_by` is that schedule

  Such a request is recorded as a `widget_requested` event with `applied:
  true`, the version and who wrote it, never the data, and is held to
  `write_interval`: one too soon is refused with `rate_limited`, for the
  task to send again. Joseph has no report for it, and reads what was
  applied in the report that ends the task (`applied_for_report/1`). Any
  other request from that task (a delete, a change of spec, a removal,
  data for another widget) is a request like any other.

  `set_data` and `append_data` take `images`, pictures by name, each a
  file in the task's own files area (`Joseph.Widgets.Images`). The request
  keeps the file's address, never its bytes: the file is read when the
  request is checked and again when it is applied, so one deleted in
  between fails the apply.

  The text of a request is a task's output: data, never an instruction.
  """

  import Ecto.Query, only: [from: 2]

  alias Joseph.Repo
  alias Joseph.Schedules.{Schedule, State}
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Session}
  alias Joseph.Tasks
  alias Joseph.Widgets

  @ops ~w(create update delete set_data append_data remove_data)
  @fields %{
    "create" => ~w(spec notes),
    "update" => ~w(spec notes version drop_data),
    "delete" => [],
    "set_data" => ~w(values series images error),
    "append_data" => ~w(values series images error),
    "remove_data" => ~w(values series)
  }
  @required %{"create" => ["spec"], "update" => ["spec"]}
  @max_reason 300
  @max_key 200

  @doc "The operations a request may name."
  def ops, do: @ops

  @doc "The fields each operation takes, besides `widget`, `op`, `reason` and `key`."
  def fields, do: @fields

  @doc "How many requests `complete_task` takes at once."
  def max_batch, do: Widgets.limits()[:max_requests_per_minute]

  # Checking -------------------------------------------------------------------

  @doc """
  Checks a request as the task `task_id` gives it; the images it names
  must be in that task's own files area. Returns `{:ok, request, reason}`,
  where `request` holds only `widget`, `op` and the operation's fields, or
  an error: `{:invalid_request, problems}`, the errors of
  `Joseph.Widgets`' writes, `{:limit, text}` or `:secret`.
  """
  def check(args, task_id) when is_map(args) do
    with {:ok, request} <- shape(args),
         :ok <- check_size(request),
         {:ok, reason} <- check_reason(args["reason"]),
         {:ok, _widget} <- run(request, dry_run: true, image_scope: {:task, task_id}) do
      {:ok, request, reason}
    end
  end

  def check(_args, _task_id),
    do: {:error, {:invalid_request, [problem("", "expected an object")]}}

  defp shape(args) do
    args = Map.reject(args, fn {_key, value} -> is_nil(value) end)
    op = args["op"]

    cond do
      not Widgets.Spec.id?(args["widget"]) ->
        {:error,
         {:invalid_request,
          [problem("/widget", "expected a widget id: lower-case letters, digits and -")]}}

      op not in @ops ->
        {:error,
         {:invalid_request, [problem("/op", "expected one of: " <> Enum.join(@ops, ", "))]}}

      true ->
        allowed = ["widget", "op", "reason", "key" | @fields[op]]

        problems =
          for key <- Enum.sort(Map.keys(args)), key not in allowed do
            problem("/#{key}", "#{op} takes no #{key}; it takes #{taken(op)}")
          end ++
            for(
              key <- Map.get(@required, op, []),
              not Map.has_key?(args, key),
              do: problem("/#{key}", "#{op} needs #{key}")
            ) ++ types(op, args)

        if problems == [],
          do: {:ok, Map.take(args, ["widget", "op" | @fields[op]])},
          else: {:error, {:invalid_request, problems}}
    end
  end

  defp taken(op) do
    case @fields[op] do
      [] -> "nothing but widget, reason and key"
      fields -> Enum.join(fields, ", ") <> ", besides widget, reason and key"
    end
  end

  defp types(op, args) do
    for {key, check, wanted} <- [
          {"spec", &is_map/1, "an object"},
          {"notes", &is_binary/1, "text"},
          {"version", &is_integer/1, "a whole number"},
          {"drop_data", &is_boolean/1, "true or false"},
          {"error", &is_binary/1, "text"},
          {"values", values_type(op), values_wanted(op)},
          {"images", &images?/1, "an object of image name to a file's address, or null"},
          {"series", series_type(op), series_wanted(op)}
        ],
        Map.has_key?(args, key),
        not check.(args[key]),
        do: problem("/#{key}", "expected #{wanted}")
  end

  defp images?(%{} = images),
    do: Enum.all?(images, fn {_name, source} -> is_nil(source) or is_binary(source) end)

  defp images?(_images), do: false

  defp values_type("remove_data"), do: &(is_list(&1) and Enum.all?(&1, fn n -> is_binary(n) end))
  defp values_type(_op), do: &is_map/1
  defp values_wanted("remove_data"), do: "a list of names"
  defp values_wanted(_op), do: "an object of values by name"
  defp series_type("remove_data"), do: &is_list/1
  defp series_type(_op), do: &is_map/1
  defp series_wanted("remove_data"), do: "a list"
  defp series_wanted(_op), do: "an object of points by series name"

  defp check_size(request) do
    size = byte_size(Jason.encode!(request))
    max = Widgets.limits()[:max_request_bytes]

    if size <= max,
      do: :ok,
      else: {:error, {:limit, "the request is #{size} bytes of #{max} allowed"}}
  end

  defp check_reason(nil), do: {:ok, nil}

  defp check_reason(reason) when is_binary(reason) do
    cond do
      String.length(reason) > @max_reason ->
        {:error,
         {:invalid_request, [problem("/reason", "at most #{@max_reason} characters are allowed")]}}

      Joseph.Transcript.redact(reason) != reason ->
        {:error, :secret}

      String.trim(reason) == "" ->
        {:ok, nil}

      true ->
        {:ok, reason}
    end
  end

  defp check_reason(_reason),
    do: {:error, {:invalid_request, [problem("/reason", "expected text")]}}

  defp problem(path, message), do: %{path: path, message: message}

  # Runs the operation a request names, as a dry run or for real.
  defp run(%{"op" => "create"} = r, opts) do
    Widgets.create(
      r["widget"],
      r["spec"],
      [notes: text(r["notes"]), by: opts[:requested_by]] ++ opts
    )
  end

  defp run(%{"op" => "update"} = r, opts) do
    Widgets.update(
      r["widget"],
      r["spec"],
      [
        notes: text(r["notes"]),
        version: r["version"],
        drop_data: r["drop_data"] == true,
        by: opts[:requested_by]
      ] ++ opts
    )
  end

  defp run(%{"op" => "delete", "widget" => id}, opts) do
    result = if opts[:dry_run], do: Widgets.get(id), else: Widgets.delete(id)

    case result do
      {:error, :not_found} -> {:error, {:not_found, id}}
      other -> other
    end
  end

  defp run(%{"op" => "set_data"} = r, opts) do
    Widgets.set_data(
      r["widget"],
      Map.get(r, "values", %{}),
      [
        series: Map.get(r, "series", %{}),
        images: r["images"],
        error: r["error"],
        by: opts[:updated_by]
      ] ++ opts
    )
  end

  defp run(%{"op" => "append_data"} = r, opts) do
    Widgets.append_data(
      r["widget"],
      Map.get(r, "values", %{}),
      Map.get(r, "series", %{}),
      [images: r["images"], error: r["error"], by: opts[:updated_by]] ++ opts
    )
  end

  defp run(%{"op" => "remove_data"} = r, opts) do
    Widgets.remove_data(
      r["widget"],
      Map.get(r, "values", []),
      Map.get(r, "series", []),
      [by: opts[:updated_by]] ++ opts
    )
  end

  defp text(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)
  defp text(_value), do: nil

  # Recording ------------------------------------------------------------------

  @doc """
  Checks a request from `caller`, a task, and records it. With `report:
  true` (the default) Joseph is sent a `widget_request` report; `false` is
  for the requests in `complete_task`, which go in its report. Returns
  `{:ok, %{request: id, widget: id, op: op, summary: text, status:
  "sent"}}`, the first request's result for a repeat, or an error, which
  adds `{:rate_limited, seconds}` for a task over its requests a minute
  and `:closed` for a session that has closed.
  """
  def submit(%Session{} = caller, args, opts \\ []) do
    with {:ok, request, reason} <- check(args, caller.id) do
      record(caller, request, reason, key(args["key"], request, reason), opts)
    end
  end

  @doc """
  Checks the requests given in `complete_task`, and then records each
  without a report of its own. Every one is checked before any is
  recorded, and a problem with any of them refuses them all:
  `{:error, {:widget_requests, [{index, reason}]}}`.
  """
  def submit_all(_caller, nil), do: {:ok, []}
  def submit_all(_caller, []), do: {:ok, []}

  def submit_all(%Session{} = caller, list) when is_list(list) do
    max = max_batch()

    checked =
      list
      |> Enum.with_index()
      |> Enum.map(fn {args, i} -> {i, args, check(args, caller.id)} end)

    failed = for {i, _args, {:error, reason}} <- checked, do: {i, reason}

    cond do
      length(list) > max ->
        {:error,
         {:widget_requests, [{nil, {:limit, "at most #{max} requests go in one report"}}]}}

      failed != [] ->
        {:error, {:widget_requests, failed}}

      true ->
        Enum.reduce_while(checked, {:ok, []}, fn {i, args, {:ok, request, reason}}, {:ok, done} ->
          case record(caller, request, reason, key(args["key"], request, reason), report: false) do
            {:ok, result} -> {:cont, {:ok, [result | done]}}
            {:error, reason} -> {:halt, {:error, {:widget_requests, [{i, reason}]}}}
          end
        end)
        |> case do
          {:ok, done} -> {:ok, Enum.reverse(done)}
          error -> error
        end
    end
  end

  def submit_all(_caller, _other),
    do:
      {:error, {:widget_requests, [{nil, {:invalid_request, [problem("", "expected a list")]}}]}}

  # The count, the repeat and the record are made in the task's own
  # process, which takes one call at a time and nothing once the session
  # has closed.
  defp record(caller, request, reason, key, opts) do
    report? = Keyword.get(opts, :report, true)

    result =
      Sessions.while_open(caller.id, fn ->
        case earlier(caller.id, key) do
          %{} = payload ->
            {:error, {:earlier, payload}}

          nil ->
            with :ok <- check_pace(caller.id),
                 {:ok, payload} <- feed_or_keep(caller, request, reason, key, report?) do
              {:ok, payload,
               %{type: "widget_requested", sender: "session/" <> caller.id, payload: payload}}
            end
        end
      end)

    case result do
      {:ok, %{"applied" => true} = payload} ->
        {:ok, answer(payload)}

      {:ok, payload} ->
        if report?, do: Tasks.report_widget_request(caller, reported(payload))
        {:ok, answer(payload)}

      {:error, {:earlier, payload}} ->
        {:ok, answer(payload)}

      error ->
        error
    end
  end

  defp answer(%{"applied" => true} = payload) do
    %{
      request: payload["id"],
      widget: payload["widget"],
      op: payload["op"],
      summary: payload["summary"],
      status: "applied",
      version: payload["version"]
    }
  end

  defp answer(payload) do
    %{
      request: payload["id"],
      widget: payload["widget"],
      op: payload["op"],
      summary: payload["summary"],
      status: "sent"
    }
  end

  # A feeder's data is written now; anything else is kept for Joseph.
  defp feed_or_keep(caller, request, reason, key, report?) do
    base = %{
      "id" => new_id(caller.id),
      "widget" => request["widget"],
      "op" => request["op"],
      "reason" => reason,
      "key" => key,
      "summary" => summary(request),
      "from" => from(caller)
    }

    case feed(caller, request) do
      {:applied, written, schedule} ->
        {:ok,
         Map.merge(base, %{
           "applied" => true,
           "by" => "schedule/" <> schedule,
           "version" => written.version,
           "report" => false
         })}

      :ask ->
        {:ok, Map.merge(base, %{"request" => request, "report" => report?})}

      {:error, _reason} = error ->
        error
    end
  end

  defp feed(caller, %{"op" => op} = request) when op in ["set_data", "append_data"] do
    case feeder(caller) do
      {:ok, schedule} ->
        fed? = fn widget ->
          if widget.fed_by == schedule, do: :ok, else: {:error, :not_fed_by}
        end

        case run(request,
               updated_by: "schedule #{schedule}",
               min_interval: true,
               only_if: fed?,
               image_scope: {:task, caller.id}
             ) do
          {:ok, written} -> {:applied, written, schedule}
          {:error, :not_fed_by} -> :ask
          {:error, _reason} = error -> error
        end

      :ask ->
        :ask
    end
  end

  defp feed(_caller, _request), do: :ask

  @doc """
  The schedule whose current run `caller` is, as `{:ok, id}`, or `:ask`.
  Everything is read again here, not taken from `caller`: the session
  must be an open worker that the scheduler started for that schedule,
  the schedule must exist, start a new session each time and not be
  paused, and the session must be its latest run.
  """
  def feeder(%Session{id: id}) do
    with %Session{kind: "worker", origin: "schedule/" <> schedule} = session <-
           Sessions.get_session(id),
         false <- Session.closed?(session),
         %Schedule{action: "new-session", paused: false} <- Joseph.Schedules.get(schedule),
         %State{last_session_id: ^id} <- Repo.get(State, schedule) do
      {:ok, schedule}
    else
      _ -> :ask
    end
  end

  # What Joseph is told of a request: never its data.
  defp reported(payload) do
    %{
      request: payload["id"],
      widget: payload["widget"],
      op: payload["op"],
      summary: payload["summary"],
      reason: payload["reason"],
      from: payload["from"]
    }
  end

  defp new_id(session_id),
    do: session_id <> "." <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  # A key the task gave, or one made from the request itself, so that a
  # task repeating a call whose answer it lost records nothing new.
  defp key(given, request, reason) when is_binary(given) and given != "" do
    if String.length(given) <= @max_key,
      do: "key:" <> given,
      else: key(nil, request, reason)
  end

  defp key(_given, request, reason) do
    digest = :crypto.hash(:sha256, canonical(%{"request" => request, "reason" => reason}))
    "hash:" <> Base.encode16(digest, case: :lower)
  end

  defp canonical(%{} = map) do
    pairs =
      map
      |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
      |> Enum.map(fn {key, value} -> [Jason.encode!(to_string(key)), ":", canonical(value)] end)

    ["{", Enum.intersperse(pairs, ","), "}"]
  end

  defp canonical(list) when is_list(list),
    do: ["[", Enum.intersperse(Enum.map(list, &canonical/1), ","), "]"]

  defp canonical(value), do: Jason.encode!(value)

  defp earlier(session_id, key) do
    Repo.one(
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "widget_requested" and
            fragment("json_extract(?, '$.key') = ?", e.payload, ^key),
        order_by: [desc: e.seq],
        limit: 1,
        select: e.payload
    )
  end

  defp check_pace(session_id) do
    max = Widgets.limits()[:max_requests_per_minute]
    now = DateTime.utc_now()
    since = DateTime.add(now, -60, :second)

    times =
      Repo.all(
        from e in Event,
          where:
            e.session_id == ^session_id and e.type == "widget_requested" and
              e.inserted_at > ^since,
          order_by: [desc: e.seq],
          limit: ^max,
          select: e.inserted_at
      )

    if length(times) < max do
      :ok
    else
      oldest = List.last(times)
      {:error, {:rate_limited, max(60 - DateTime.diff(now, oldest), 1)}}
    end
  end

  @doc """
  Who a task is, in a few words for Joseph and the card: the schedule
  that fired it, or its name.
  """
  def from(%Session{origin: "schedule/" <> id}), do: "schedule #{id}"
  def from(%Session{name: name}) when is_binary(name) and name != "", do: "task #{cut(name, 60)}"
  def from(%Session{id: id}), do: "task #{id}"

  defp cut(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  # Joseph's decision -----------------------------------------------------------

  @doc """
  Joseph's decision on the request `id`: `"apply"`, `"edit"` with
  `changes` (fields of the request's operation, which take the place of
  the task's), or `"reject"`, with an optional `reason`. Returns `{:ok,
  result}`, the first decision's result again for a repeat of it, or an
  error: `{:no_request, id}`, `{:already_decided, decision}`, or what the
  write gives, in which case nothing is decided and Joseph may try again.
  """
  def decide(%Session{} = joseph, id, decision, changes \\ nil, reason \\ nil) do
    with :ok <- check_decision(decision, changes),
         {:ok, reason} <- check_reason(reason),
         {:ok, task, event} <- find(id) do
      :global.trans(
        {{__MODULE__, id}, self()},
        fn -> decide_locked(joseph, task, event.payload, decision, changes, reason) end,
        [node()]
      )
    end
  end

  defp check_decision(decision, changes) do
    cond do
      decision not in ["apply", "edit", "reject"] ->
        {:error, {:invalid_request, [problem("/decision", "expected apply, edit or reject")]}}

      decision == "edit" and not (is_map(changes) and map_size(changes) > 0) ->
        {:error, {:invalid_request, [problem("/changes", "edit needs the fields to change")]}}

      decision != "edit" and changes not in [nil, %{}] ->
        {:error, {:invalid_request, [problem("/changes", "only edit takes changes")]}}

      true ->
        :ok
    end
  end

  defp decide_locked(joseph, task, payload, decision, changes, reason) do
    case decided(task.id, payload["id"]) || applied(payload) do
      %{"decision" => earlier} = done ->
        if earlier == past(decision),
          do: {:ok, Map.put(done["result"] || %{}, "already_decided", true)},
          else: {:error, {:already_decided, earlier}}

      nil ->
        carry_out(joseph, task, payload, decision, changes, reason)
    end
  end

  # A feeder's request was applied when it was made.
  defp applied(%{"applied" => true} = payload) do
    %{
      "decision" => "applied",
      "result" => %{
        "request" => payload["id"],
        "widget" => payload["widget"],
        "op" => payload["op"],
        "decision" => "applied",
        "version" => payload["version"],
        "by" => payload["by"]
      }
    }
  end

  defp applied(_payload), do: nil

  defp past("apply"), do: "applied"
  defp past("edit"), do: "edited"
  defp past("reject"), do: "rejected"

  defp carry_out(joseph, task, payload, "reject", _changes, reason) do
    result = %{
      "request" => payload["id"],
      "widget" => payload["widget"],
      "op" => payload["op"],
      "decision" => "rejected"
    }

    note(joseph, task, payload, "rejected", reason, result, nil)
    {:ok, result}
  end

  defp carry_out(joseph, task, payload, decision, changes, reason) do
    stored = payload["request"]

    with {:ok, request} <- edited(stored, decision, changes),
         {:ok, written} <-
           run(request,
             requested_by: requester(task),
             updated_by: "Joseph, for #{payload["from"]}",
             min_interval: true,
             image_scope: {:task, task.id}
           ) do
      version = version(written)

      result =
        %{
          "request" => payload["id"],
          "widget" => payload["widget"],
          "op" => payload["op"],
          "decision" => past(decision),
          "version" => version
        }
        |> then(fn r ->
          if decision == "edit", do: Map.put(r, "edited", Enum.sort(Map.keys(changes))), else: r
        end)
        |> then(fn r ->
          if payload["op"] == "delete", do: Map.put(r, "moved_to", written), else: r
        end)

      note(joseph, task, payload, past(decision), reason, result, version)
      {:ok, result}
    end
  end

  # The request with Joseph's edits, checked again as a whole. The widget
  # and the operation stay the task's.
  defp edited(stored, "apply", _changes), do: {:ok, stored}

  defp edited(stored, "edit", changes) do
    case Map.keys(changes) -- @fields[stored["op"]] do
      [] ->
        merged =
          stored
          |> Map.merge(changes)
          |> Map.reject(fn {_key, value} -> is_nil(value) end)

        with {:ok, request} <- shape(merged), :ok <- check_size(request), do: {:ok, request}

      extra ->
        {:error,
         {:invalid_request,
          Enum.map(extra, &problem("/changes/#{&1}", "#{stored["op"]} takes no #{&1}"))}}
    end
  end

  defp version(%Widgets.Widget{version: version}), do: version
  defp version(_moved_to), do: nil

  defp requester(%Session{origin: "schedule/" <> _ = origin}), do: origin
  defp requester(%Session{id: id}), do: "session/" <> id

  # The decision goes in the task's log, where it is looked up, and in
  # Joseph's: a `widget_changed` event for a change, as for Joseph's own
  # writes, and a `widget_request_decided` event for a rejection. Neither
  # holds the data.
  defp note(joseph, task, payload, decision, reason, result, version) do
    Sessions.append_event(task.id, %{
      type: "widget_request_decided",
      sender: "session/" <> joseph.id,
      payload: %{
        request: payload["id"],
        widget: payload["widget"],
        op: payload["op"],
        decision: decision,
        reason: reason,
        version: version,
        result: result
      }
    })

    {type, extra} =
      if decision == "rejected",
        do: {"widget_request_decided", %{decision: decision, reason: reason}},
        else: {"widget_changed", %{decision: decision, version: version, result: result}}

    Sessions.append_event(joseph.id, %{
      type: type,
      sender: "session/" <> joseph.id,
      payload:
        Map.merge(extra, %{
          widget: payload["widget"],
          op: payload["op"],
          request: payload["id"],
          task: task.id
        })
    })
  end

  defp find(id) when is_binary(id) do
    with [session_id, _] <- String.split(id, ".", parts: 2),
         {:ok, session_id} <- Ecto.UUID.cast(session_id),
         %Session{kind: kind} = task when kind in ["worker", "long-running"] <-
           Sessions.get_session(session_id),
         %Event{} = event <-
           Repo.one(
             from e in Event,
               where:
                 e.session_id == ^session_id and e.type == "widget_requested" and
                   fragment("json_extract(?, '$.id') = ?", e.payload, ^id),
               limit: 1
           ) do
      {:ok, task, event}
    else
      _ -> {:error, {:no_request, id}}
    end
  end

  defp find(id), do: {:error, {:no_request, id}}

  defp decided(session_id, id) do
    Repo.one(
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "widget_request_decided" and
            fragment("json_extract(?, '$.request') = ?", e.payload, ^id),
        order_by: [desc: e.seq],
        limit: 1,
        select: e.payload
    )
  end

  # For the task's report ---------------------------------------------------

  @doc """
  What the report that ends a task says of its widget requests: those
  made in `complete_task`, which had no report of their own, as a list of
  `%{request, widget, op, summary}`.
  """
  def for_report(session_id) do
    Repo.all(
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "widget_requested" and
            fragment("json_extract(?, '$.report') = 0", e.payload) and
            fragment("json_extract(?, '$.applied') IS NULL", e.payload),
        order_by: e.seq,
        select: %{
          request: fragment("json_extract(?, '$.id')", e.payload),
          widget: fragment("json_extract(?, '$.widget')", e.payload),
          op: fragment("json_extract(?, '$.op')", e.payload),
          summary: fragment("json_extract(?, '$.summary')", e.payload)
        }
    )
  end

  @doc """
  What the report that ends a task says of the data it wrote as a
  widget's feeder: `{list, more}`, the latest 20 writes as `%{request,
  widget, op, summary, version}`, oldest first, and how many earlier ones
  are left out.
  """
  def applied_for_report(session_id) do
    query =
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "widget_requested" and
            fragment("json_extract(?, '$.applied') = 1", e.payload)

    count = Repo.aggregate(query, :count)

    list =
      Repo.all(
        from e in query,
          order_by: [desc: e.seq],
          limit: 20,
          select: %{
            request: fragment("json_extract(?, '$.id')", e.payload),
            widget: fragment("json_extract(?, '$.widget')", e.payload),
            op: fragment("json_extract(?, '$.op')", e.payload),
            summary: fragment("json_extract(?, '$.summary')", e.payload),
            version: fragment("json_extract(?, '$.version')", e.payload)
          }
      )

    {Enum.reverse(list), max(count - length(list), 0)}
  end

  # Summaries ----------------------------------------------------------------

  @doc """
  A request in a line, without its data: `append_data to calories-today:
  2 values, 3 points in 1 series`.
  """
  def summary(%{"op" => op, "widget" => widget} = request) do
    head =
      case op do
        "create" -> "create #{widget}"
        "update" -> "update #{widget}"
        "delete" -> "delete #{widget}"
        "set_data" -> "set_data on #{widget}"
        "append_data" -> "append_data to #{widget}"
        "remove_data" -> "remove_data from #{widget}"
      end

    case parts(op, request) do
      [] -> head
      parts -> head <> ": " <> Enum.join(parts, ", ")
    end
  end

  defp parts("create", r), do: ["a spec of #{count_nodes(r["spec"]["body"])} nodes"]

  defp parts("update", r) do
    ["a new spec of #{count_nodes(r["spec"]["body"])} nodes"] ++
      if(r["drop_data"] == true, do: ["dropping data it no longer declares"], else: [])
  end

  defp parts("delete", _r), do: []

  defp parts(op, r) when op in ["set_data", "append_data"] do
    values = Map.get(r, "values", %{})
    series = Map.get(r, "series", %{})
    images = Map.get(r, "images", %{})
    points = series |> Map.values() |> Enum.map(&if(is_list(&1), do: length(&1), else: 0))
    {removed, set} = Enum.split_with(images, fn {_name, source} -> is_nil(source) end)

    noun_values(map_size(values)) ++
      if(series == %{},
        do: [],
        else: ["#{Tasks.count(Enum.sum(points), "point")} in #{map_size(series)} series"]
      ) ++
      if(set == [], do: [], else: [Tasks.count(length(set), "image")]) ++
      if(removed == [], do: [], else: [Tasks.count(length(removed), "image") <> " removed"]) ++
      if(is_binary(r["error"]), do: ["an error message"], else: [])
  end

  defp parts("remove_data", r) do
    noun_values(length(Map.get(r, "values", []))) ++
      case length(Map.get(r, "series", [])) do
        0 -> []
        n -> ["#{n} series"]
      end
  end

  defp noun_values(0), do: []
  defp noun_values(n), do: [Tasks.count(n, "value")]

  defp count_nodes(%{} = node) do
    1 + (node |> Map.get("children", []) |> List.wrap() |> Enum.map(&count_nodes/1) |> Enum.sum())
  end

  defp count_nodes(_other), do: 0
end
