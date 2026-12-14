defmodule Joseph.Widgets.Requests do
  @moduledoc """
  Requests from tasks to change a widget (phase 2 of
  `docs/widgets-plan.md`). Tasks never write widgets: they ask, and Joseph
  decides.

  A task asks with the `request_widget_change` tool, or with
  `widget_requests` in `complete_task`. A request names the widget and the
  operation (`create`, `update`, `delete`, `set_data`, `append_data` or
  `remove_data`) with the fields that operation takes, and may give a
  `reason` and a `key`. It is checked when it is made: first what costs
  little (its shape, size, reason and key, whether it repeats an earlier
  one, and the task's requests a minute), then, with every check the write
  itself would make, by a dry run (`Joseph.Widgets`' `dry_run`), so the
  task hears at once what is wrong. One that passes is recorded as a
  `widget_requested` event in the task's own log, which holds the request
  and is the only copy of its data, and gets an id, `<task id>.<random>`.
  It also holds the widget's `identity/1` as it was (`target`), and a
  decision applies the request only to that widget: one deleted and made
  again, restored or given a new spec since refuses it.

  Joseph hears of a request in a `widget_request` report, which holds a
  summary (`summary/1`) and never the data, or, for those in
  `complete_task`, in the report that ends the task (`for_report/1`). The
  reports go to Joseph's session whoever started the task, since only
  Joseph decides. A report that cannot be delivered is an error for the
  task, which repeats the request to send it again. Joseph calls
  `apply_widget_request`, which is `decide/5`: the stored request is
  applied as it is, applied with Joseph's edits, or rejected.

  A decision is made under a lock of the request's own, so two calls at
  once cannot both make one. It is first marked in the task's log
  (`widget_request_deciding`); then the write and its record in Joseph's
  log (`widget_changed`, or `widget_request_decided` for a rejection) are
  made together in Joseph's own session process, only while that
  conversation is open (`Joseph.Sessions.while_open/2`), so a reset
  between Joseph's call and the write leaves nothing written and nothing
  claimed. A copy goes in the task's log (`widget_request_decided`), where
  decisions are looked up; if it is missing, the mark leads to the record
  in Joseph's log, which is copied then. None of these holds the data.

  Limits (`Joseph.Widgets.limits/0`): `max_request_bytes` (256 KB) for
  one request as JSON, `max_requests_per_minute` (10) for each task,
  counted from its log in its session's process so that calls made at once
  cannot pass it, `@max_batch` (10) requests in one `complete_task`, and
  `write_interval` (a second) between writes to one widget that come from
  a task. A request that holds anything `Joseph.Secrets.secret?/2`
  objects to is refused, as Joseph's own writes are. A task repeating a
  request (the same `key`, or with no key the same request) gets the first
  one back and nothing new is recorded. Keys are kept only as a hash.

  The requests in `complete_task` are all checked before any is recorded
  (`prepare_all/2`), and recorded in the same call to the task's process
  that completes it (`commit_all/2`), so a completion refused for input
  the task has not read leaves no request and no write behind.

  A widget's feeder (phase 3). Joseph may name a schedule in a widget's
  `fed_by`, which no task can set. A `set_data` or `append_data` request
  from a task that schedule fired is then applied at once, without Joseph,
  when every one of these holds (`feeder/1`, and all of it checked again
  under the widgets lock as the write is made, with `only_if`):

    * the request is made in the task's own process (`while_open/2`), so
      the task has not closed
    * the task is a worker whose `origin`, which only the scheduler sets,
      is `schedule/<id>`
    * that schedule exists, starts a new session and is not paused
    * the task is the schedule's latest run (`last_session_id` in its
      `Joseph.Schedules.State`), started by the schedule's file as it is
      now (`last_session_version`), not an older run still going, nor a
      run of a schedule since replaced, or deleted and made again
    * the widget's `fed_by` is that schedule

  Changing, pausing, deleting or running a schedule is done under the
  same lock (`Joseph.Widgets.exclusive/1`).

  Such a request is recorded as a `widget_requested` event with `applied:
  true`, the version and who wrote it, never the data, and is held to
  `write_interval`: one too soon is refused with `rate_limited`, for the
  task to send again. Joseph has no report for it, and reads what was
  applied in the report that ends the task (`applied_for_report/1`). Any
  other request from that task (a delete, a change of spec, a removal,
  data for another widget) is a request like any other.

  `set_data` and `append_data` take `images`, pictures by name, each a
  file in the task's own files area (`Joseph.Widgets.Images`). The request
  keeps the file's address, never its bytes, and the SHA-256 of what the
  check read (`pins`): the file is read again when the request is
  applied, and a file deleted or changed in between fails the apply, so
  Joseph applies the picture the task sent and no other. A feeder's
  request, and any other applied at once, is written with the widget's
  identity as its check found it and with the pins its check took, as a
  decision is, so the picture published is the one checked.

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
  @max_reason_bytes 1200
  @max_key_bytes 200
  @max_batch 10

  @doc "The operations a request may name."
  def ops, do: @ops

  @doc "The fields each operation takes, besides `widget`, `op`, `reason` and `key`."
  def fields, do: @fields

  @doc "How many requests `complete_task` takes at once, whatever the limit a minute."
  def max_batch, do: @max_batch

  # Checking -------------------------------------------------------------------

  @doc """
  Checks a request as the task `task_id` gives it; the images it names
  must be in that task's own files area. Returns `{:ok, request, reason}`,
  where `request` holds only `widget`, `op` and the operation's fields, or
  an error: `{:invalid_request, problems}`, the errors of
  `Joseph.Widgets`' writes, `{:limit, text}` or `:secret`.
  """
  def check(args, task_id) do
    with {:ok, request, reason, _key} <- prepare(args),
         {:ok, _target, _pins} <- dry_run(request, task_id),
         do: {:ok, request, reason}
  end

  # What costs nothing: the shape, the size, the reason and the key.
  defp prepare(args) when is_map(args) do
    with {:ok, request} <- shape(args),
         :ok <- check_size(request),
         {:ok, reason} <- check_reason(args["reason"]),
         {:ok, key} <- check_key(args["key"]) do
      {:ok, request, reason, key(key, request, reason)}
    end
  end

  defp prepare(_args), do: {:error, {:invalid_request, [problem("", "expected an object")]}}

  # The dry run, which makes every check the write would make, the images
  # it names read from the task's own files area. Returns the widget's
  # identity as it stands, which a decision must find again (nil for a
  # new widget), and the SHA-256 of each picture read, which the apply
  # must read again.
  defp dry_run(request, task_id) do
    case run(request, dry_run: true, image_scope: {:task, task_id}) do
      {:ok, widget} -> {:ok, target(request, widget), pins(request, widget)}
      error -> error
    end
  end

  defp pins(%{"images" => %{} = images}, %Widgets.Widget{images: held}) do
    for {name, source} <- images, is_binary(source), into: %{} do
      {name, held[name]["sha256"]}
    end
  end

  defp pins(_request, _widget), do: %{}

  defp target(%{"op" => "create"}, _widget), do: nil

  # A dry run of an update gives the widget as it would be, a version on.
  defp target(%{"op" => "update"}, %Widgets.Widget{} = widget),
    do: Widgets.identity(%{widget | version: widget.version - 1})

  defp target(_request, %Widgets.Widget{} = widget), do: Widgets.identity(widget)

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
      String.length(reason) > @max_reason or byte_size(reason) > @max_reason_bytes ->
        {:error,
         {:invalid_request,
          [
            problem(
              "/reason",
              "at most #{@max_reason} characters (#{@max_reason_bytes} bytes) are allowed"
            )
          ]}}

      Joseph.Secrets.secret?(reason) ->
        {:error, :secret}

      String.trim(reason) == "" ->
        {:ok, nil}

      true ->
        {:ok, reason}
    end
  end

  defp check_reason(_reason),
    do: {:error, {:invalid_request, [problem("/reason", "expected text")]}}

  defp check_key(nil), do: {:ok, nil}

  defp check_key(key) when is_binary(key) do
    if byte_size(key) <= @max_key_bytes,
      do: {:ok, if(String.trim(key) == "", do: nil, else: key)},
      else:
        {:error,
         {:invalid_request, [problem("/key", "at most #{@max_key_bytes} bytes are allowed")]}}
  end

  defp check_key(_key), do: {:error, {:invalid_request, [problem("/key", "expected text")]}}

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
    result =
      if opts[:dry_run],
        do: Widgets.get(id),
        else: Widgets.delete(id, Keyword.take(opts, [:identity, :min_interval]))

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
  Checks a request from `caller`, a task, records it and tells Joseph of
  it in a `widget_request` report. Returns `{:ok, %{request: id, widget:
  id, op: op, summary: text, status: "sent"}}` (or `"applied"`, with the
  version, for a feeder's data), the first request's result for a repeat,
  which also sends its report again while it waits for Joseph, or an
  error, which adds `{:rate_limited, seconds}` for a task over its
  requests a minute, `:closed` for a session that has closed and
  `{:not_delivered, id}` for a request kept that Joseph could not be told
  of.
  """
  def submit(%Session{} = caller, args) do
    with {:ok, request, reason, key} <- prepare(args) do
      case earlier(caller.id, key) do
        %{} = payload ->
          repeated(caller, payload)

        nil ->
          with :ok <- check_pace(caller.id, 1),
               {:ok, target, pins} <- dry_run(request, caller.id) do
            record(caller, %{
              request: request,
              reason: reason,
              key: key,
              target: target,
              pins: pins
            })
          end
      end
    end
  end

  @doc """
  Checks the requests given in `complete_task`, before anything is
  recorded or written: at most `max_batch/0`, each as `submit/2` checks
  one, and those that do not repeat an earlier request within the task's
  requests a minute. Returns `{:ok, batch}`, for `commit_all/2`, or
  `{:error, {:widget_requests, [{index, reason}]}}`.
  """
  def prepare_all(_caller, nil), do: {:ok, []}
  def prepare_all(_caller, []), do: {:ok, []}

  def prepare_all(%Session{} = caller, list) when is_list(list) do
    if length(list) > @max_batch do
      {:error,
       {:widget_requests, [{nil, {:limit, "at most #{@max_batch} requests go in one report"}}]}}
    else
      prepared =
        list
        |> Enum.with_index()
        |> Enum.map(fn {args, i} ->
          case prepare(args) do
            {:ok, request, reason, key} ->
              {i, {:ok, %{index: i, request: request, reason: reason, key: key}}}

            error ->
              {i, error}
          end
        end)

      with [] <- for({i, {:error, reason}} <- prepared, do: {i, reason}),
           items = for({_i, {:ok, item}} <- prepared, do: item),
           fresh = fresh(caller, items),
           :ok <- batch_pace(caller.id, fresh) do
        checked =
          Enum.map(items, fn item ->
            if item in fresh,
              do: {item, dry_run(item.request, caller.id)},
              else: {item, {:ok, :repeat, %{}}}
          end)

        case for({item, {:error, reason}} <- checked, do: {item.index, reason}) do
          [] ->
            {:ok,
             for(
               {item, {:ok, target, pins}} <- checked,
               do: Map.merge(item, %{target: target, pins: pins})
             )}

          failed ->
            {:error, {:widget_requests, failed}}
        end
      else
        failed when is_list(failed) -> {:error, {:widget_requests, failed}}
        {:error, reason} -> {:error, {:widget_requests, [{nil, reason}]}}
      end
    end
  end

  def prepare_all(_caller, _other),
    do:
      {:error, {:widget_requests, [{nil, {:invalid_request, [problem("", "expected a list")]}}]}}

  # The items that repeat no earlier request, nor one before them in the
  # same list.
  defp fresh(caller, items) do
    {fresh, _keys} =
      Enum.reduce(items, {[], MapSet.new()}, fn item, {fresh, keys} ->
        if MapSet.member?(keys, item.key) or earlier(caller.id, item.key),
          do: {fresh, MapSet.put(keys, item.key)},
          else: {[item | fresh], MapSet.put(keys, item.key)}
      end)

    Enum.reverse(fresh)
  end

  defp batch_pace(session_id, fresh), do: check_pace(session_id, length(fresh))

  @doc """
  Records a batch from `prepare_all/2`, in the task's own process, as
  part of the call that completes it (`Joseph.Sessions.set_status/4`).
  A feeder's data is written now; the rest is kept for Joseph, with no
  report of its own. Returns `{:ok, events}`, or `{:error, reason,
  events}` when a write fails part way: the events then record only the
  writes made before it, so nothing written goes unrecorded and no request
  is left for Joseph from a completion that did not happen.
  """
  def commit_all(%Session{} = caller, batch) do
    fresh = fresh(caller, batch)

    case check_pace(caller.id, length(fresh)) do
      :ok ->
        Enum.reduce_while(fresh, {:ok, []}, fn item, {:ok, done} ->
          case feed_or_keep(caller, Map.put(item, :report, false)) do
            {:ok, payload} ->
              {:cont, {:ok, [{payload, event(caller, payload)} | done]}}

            {:error, reason} ->
              applied = for {%{"applied" => true}, event} <- done, do: event
              {:halt, {:error, {:widget_requests, [{item.index, reason}]}, Enum.reverse(applied)}}
          end
        end)
        |> case do
          {:ok, done} -> {:ok, done |> Enum.reverse() |> Enum.map(&elem(&1, 1))}
          error -> error
        end

      {:error, reason} ->
        {:error, {:widget_requests, [{nil, reason}]}, []}
    end
  end

  defp event(caller, payload),
    do: %{type: "widget_requested", sender: "session/" <> caller.id, payload: payload}

  # The count, the repeat and the record are made in the task's own
  # process, which takes one call at a time and nothing once the session
  # has closed.
  defp record(caller, item) do
    result =
      Sessions.while_open(caller.id, fn ->
        case earlier(caller.id, item.key) do
          %{} = payload ->
            {:error, {:earlier, payload}}

          nil ->
            with :ok <- check_pace(caller.id, 1),
                 {:ok, payload} <- feed_or_keep(caller, Map.put(item, :report, true)) do
              {:ok, payload, event(caller, payload)}
            end
        end
      end)

    case result do
      {:ok, %{"applied" => true} = payload} -> {:ok, answer(payload)}
      {:ok, payload} -> report(caller, payload)
      {:error, {:earlier, payload}} -> repeated(caller, payload)
      error -> error
    end
  end

  # A repeat gets the first answer. A request still waiting for Joseph is
  # reported again, which reaches a Joseph that did not get it the first
  # time and changes nothing for one that did.
  defp repeated(caller, payload) do
    if payload["report"] == true and is_nil(payload["applied"]) and
         is_nil(decided(caller.id, payload["id"])),
       do: report(caller, payload),
       else: {:ok, answer(payload)}
  end

  defp report(caller, payload) do
    case Tasks.report_widget_request(caller, reported(payload)) do
      :ok -> {:ok, answer(payload)}
      {:error, _reason} -> {:error, {:not_delivered, payload["id"]}}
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
  defp feed_or_keep(caller, %{request: request} = item) do
    base = %{
      "id" => new_id(caller.id),
      "widget" => request["widget"],
      "op" => request["op"],
      "reason" => item.reason,
      "key" => item.key.stored,
      "summary" => summary(request),
      "bytes" => byte_size(Jason.encode!(request)),
      "from" => from(caller)
    }

    case feed(caller, request, item.target, item.pins) do
      {:applied, written, schedule} ->
        {:ok,
         Map.merge(base, %{
           "applied" => true,
           "by" => "schedule/" <> schedule,
           "version" => written.version,
           "report" => false
         })}

      :ask ->
        {:ok,
         base
         |> Map.merge(%{"request" => request, "target" => item.target, "report" => item.report})
         |> then(fn p -> if item.pins == %{}, do: p, else: Map.put(p, "pins", item.pins) end)}

      {:error, _reason} = error ->
        error
    end
  end

  defp feed(caller, %{"op" => op} = request, target, pins)
       when op in ["set_data", "append_data"] do
    case feeder(caller) do
      {:ok, schedule, version} ->
        # All of it again under the widgets' lock, as the write is made.
        still? = fn widget ->
          cond do
            widget.fed_by != schedule -> {:error, :not_fed_by}
            current_run(schedule, caller.id) != {:ok, version} -> {:error, :not_fed_by}
            true -> :ok
          end
        end

        # To the widget the check found, and with the pictures the check
        # read, as a decision is: each is read again for the write, and
        # one changed in between is refused.
        with {:ok, pins} <- feeder_pins(request, pins) do
          case run(
                 request,
                 [
                   updated_by: "schedule #{schedule}",
                   min_interval: true,
                   only_if: still?,
                   image_scope: {:task, caller.id},
                   image_pins: pins
                 ] ++ if(target, do: [identity: target], else: [])
               ) do
            {:ok, written} -> {:applied, written, schedule}
            {:error, :not_fed_by} -> :ask
            {:error, _reason} = error -> error
          end
        end

      :ask ->
        :ask
    end
  end

  defp feed(_caller, _request, _target, _pins), do: :ask

  # The SHA-256 the check read for each picture a feeder's request names,
  # which the write must read again. A picture with none is refused,
  # never written unpinned.
  defp feeder_pins(request, pins) do
    pins = pins || %{}

    case for {name, source} <- request["images"] || %{},
             is_binary(source),
             not is_binary(pins[name]),
             do: name do
      [] ->
        {:ok, pins}

      missing ->
        {:error,
         {:invalid_data,
          for(
            name <- Enum.sort(missing),
            do: problem("/images/#{name}", "the picture was not checked; send the request again")
          )}}
    end
  end

  @doc """
  The schedule whose current run `caller` is, as `{:ok, id, version}`,
  with the version of the schedule's file, or `:ask`. Everything is read
  again here, not taken from `caller`: the session must be an open worker
  that the scheduler started for that schedule, the schedule must exist,
  start a new session each time and not be paused, and the session must
  be its latest run, started by the file as it is now.
  """
  def feeder(%Session{id: id}) do
    with %Session{kind: "worker", origin: "schedule/" <> schedule} = session <-
           Sessions.get_session(id),
         false <- Session.closed?(session),
         {:ok, version} <- current_run(schedule, id) do
      {:ok, schedule, version}
    else
      _ -> :ask
    end
  end

  defp current_run(schedule, id) do
    with %Schedule{action: "new-session", paused: false, version: version} <-
           Joseph.Schedules.get(schedule),
         %State{last_session_id: ^id, last_session_version: ^version} <-
           Repo.get(State, schedule) do
      {:ok, version}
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

  @doc """
  A `widget_requested` event's payload as anyone but its task's process
  may see it, in `get_task` for one: the request's id, widget, operation,
  summary, size and state, never its data, reason or key.
  """
  def public_payload(%{} = payload) do
    payload
    |> Map.take(["id", "widget", "op", "summary", "bytes", "applied", "version", "by", "from"])
    |> Map.put_new_lazy("bytes", fn ->
      if is_map(payload["request"]), do: byte_size(Jason.encode!(payload["request"]))
    end)
  end

  defp new_id(session_id),
    do: session_id <> "." <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  # A key the task gave, kept only as `hash_key/1` makes it, or one made
  # from the request itself, so that a task repeating a call whose answer
  # it lost records nothing new: `stored` is what the event keeps, `forms`
  # what an earlier event may hold for the same key.
  defp key(given, _request, _reason) when is_binary(given) do
    [stored | _] = forms = key_forms(given)
    %{stored: stored, forms: forms}
  end

  # One made from the request is an HMAC of it too, as `hash_key/1` makes
  # one, so that the log never holds a plain hash of a request's data; an
  # earlier release kept a plain SHA-256 (`hash:`), which still matches.
  defp key(nil, request, reason) do
    content = canonical(%{"request" => request, "reason" => reason})
    stored = "request:" <> hmac(content)
    %{stored: stored, forms: [stored, "hash:" <> sha256(content)]}
  end

  @doc """
  An idempotency key as the logs keep it: never the key itself, which an
  agent may have made from anything, data included, and never a plain
  hash of it, from which a key that can be guessed could be found by
  trying. It is an HMAC-SHA256 under a key that is derived from the
  server's own secret (the endpoint's `secret_key_base`, kept as the
  server keeps it and never given out) and never stored.
  """
  def hash_key(key) when is_binary(key), do: "hmac:" <> hmac(key)

  @doc """
  Every form a log may hold `key` in, the one `hash_key/1` makes first:
  an earlier release kept a plain SHA-256 (`key:`), which still matches,
  so that a call repeated across the upgrade gets the first one's answer.
  When the server's secret changes, a key given before that is taken as
  new, which is safe: keys guard a retry made soon after its call, and
  the write a repeat makes is checked as any other is.
  """
  def key_forms(key) when is_binary(key), do: [hash_key(key), "key:" <> sha256(key)]

  defp hmac(data),
    do: Base.encode16(:crypto.mac(:hmac, :sha256, key_secret(), data), case: :lower)

  defp sha256(data), do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)

  defp key_secret do
    base = Application.fetch_env!(:joseph, JosephWeb.Endpoint)[:secret_key_base]

    case :persistent_term.get({__MODULE__, :key_secret}, nil) do
      {^base, secret} ->
        secret

      _ ->
        secret =
          Plug.Crypto.KeyGenerator.generate(base, "joseph widget idempotency keys", length: 32)

        :persistent_term.put({__MODULE__, :key_secret}, {base, secret})
        secret
    end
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

  defp earlier(session_id, %{forms: forms}) do
    Repo.one(
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "widget_requested" and
            fragment("json_extract(?, '$.key')", e.payload) in ^forms,
        order_by: [desc: e.seq],
        limit: 1,
        select: e.payload
    )
  end

  # Whether `count` more requests fit the task's requests a minute.
  defp check_pace(_session_id, 0), do: :ok

  defp check_pace(session_id, count) do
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

    cond do
      length(times) + count <= max ->
        :ok

      # More than a minute's worth at once can never fit.
      count > max ->
        {:error, {:limit, "at most #{max} requests a minute are allowed, and these are #{count}"}}

      true ->
        # The time the oldest that must go out of the minute has to wait.
        oldest = Enum.at(times, max - count)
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
  error: `{:no_request, id}`, `{:already_decided, decision}`,
  `{:widget_changed, id}` when the widget is not the one the request was
  made for, `:conversation_ended` when Joseph's session closed first, or
  what the write gives. On an error nothing is written or decided, and
  Joseph may try again.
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
    case decided(task.id, payload["id"]) || applied(payload) || reconciled(task, payload) do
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

  # A decision recorded in Joseph's log whose copy never reached the
  # task's: the marks in the task's log say whose log to look in. It is
  # copied now.
  defp reconciled(task, payload) do
    task.id
    |> deciders(payload["id"])
    |> Enum.find_value(fn joseph_id ->
      case recorded(joseph_id, payload["id"]) do
        %{"decision" => decision, "result" => result} = record ->
          copy(task, joseph_id, payload, decision, record["reason"], result)
          %{"decision" => decision, "result" => result}

        _ ->
          nil
      end
    end)
  end

  defp past("apply"), do: "applied"
  defp past("edit"), do: "edited"
  defp past("reject"), do: "rejected"

  defp carry_out(joseph, task, payload, decision, changes, reason) do
    with {:ok, request} <- edited(payload["request"], decision, changes),
         {:ok, _mark} <- mark(joseph, task, payload, decision),
         {:ok, result} <-
           in_conversation(joseph, task, payload, request, decision, changes, reason) do
      copy(task, joseph.id, payload, result["decision"], reason, result)
      {:ok, result}
    end
  end

  # The write and its record in Joseph's log, made together in Joseph's
  # session process, and only while that conversation is open.
  defp in_conversation(joseph, task, payload, request, decision, changes, reason) do
    result =
      Sessions.while_open(joseph.id, fn ->
        with {:ok, result} <- write(task, payload, request, decision, changes) do
          {:ok, result, record_event(joseph, task, payload, reason, result)}
        end
      end)

    case result do
      {:error, :closed} -> {:error, :conversation_ended}
      other -> other
    end
  end

  defp write(_task, payload, _request, "reject", _changes) do
    {:ok,
     %{
       "request" => payload["id"],
       "widget" => payload["widget"],
       "op" => payload["op"],
       "decision" => "rejected"
     }}
  end

  defp write(task, payload, request, decision, changes) do
    identity = if payload["target"], do: [identity: payload["target"]], else: []

    with {:ok, pins} <- pins_for(payload, request),
         {:ok, written} <-
           run(
             request,
             [
               requested_by: requester(task),
               updated_by: "Joseph, for #{payload["from"]}",
               min_interval: true,
               image_scope: {:task, task.id},
               image_pins: pins
             ] ++ identity
           ) do
      {:ok,
       %{
         "request" => payload["id"],
         "widget" => payload["widget"],
         "op" => payload["op"],
         "decision" => past(decision),
         "version" => version(written)
       }
       |> then(fn r ->
         if decision == "edit", do: Map.put(r, "edited", Enum.sort(Map.keys(changes))), else: r
       end)
       |> then(fn r ->
         if payload["op"] == "delete", do: Map.put(r, "moved_to", written), else: r
       end)}
    end
  end

  # The SHA-256 each picture of the task's must still have: those the
  # check pinned. A picture Joseph's edit names afresh is Joseph's choice,
  # read as it is now. A request kept before pictures were pinned is
  # refused, never applied unpinned.
  defp pins_for(payload, request) do
    stored = payload["request"]["images"] || %{}
    pins = payload["pins"] || %{}

    {pinned, problems} =
      for {name, source} <- request["images"] || %{},
          is_binary(source),
          source == stored[name],
          reduce: {%{}, []} do
        {pinned, problems} ->
          case pins[name] do
            pin when is_binary(pin) ->
              {Map.put(pinned, name, pin), problems}

            _ ->
              {pinned,
               [
                 problem(
                   "/images/#{name}",
                   "the request was kept before its pictures were pinned to what the task " <>
                     "sent; ask the task to send it again"
                 )
                 | problems
               ]}
          end
      end

    if problems == [],
      do: {:ok, pinned},
      else: {:error, {:invalid_data, Enum.reverse(problems)}}
  end

  # The request with Joseph's edits, checked again as a whole. The widget
  # and the operation stay the task's.
  defp edited(_stored, "reject", _changes), do: {:ok, nil}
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

  # Before anything is written, the task's log says that Joseph's session
  # is deciding the request, so that its record can be found from there.
  defp mark(joseph, task, payload, decision) do
    Sessions.append_event(task.id, %{
      type: "widget_request_deciding",
      sender: "session/" <> joseph.id,
      payload: %{request: payload["id"], decision: decision, joseph: joseph.id}
    })
  end

  # The record in Joseph's log: a `widget_changed` event for a change, as
  # for Joseph's own writes, and a `widget_request_decided` event for a
  # rejection. Neither holds the data.
  defp record_event(joseph, task, payload, reason, result) do
    decision = result["decision"]

    {type, extra} =
      if decision == "rejected",
        do: {"widget_request_decided", %{decision: decision, reason: reason, result: result}},
        else:
          {"widget_changed",
           %{decision: decision, reason: reason, version: result["version"], result: result}}

    %{
      type: type,
      sender: "session/" <> joseph.id,
      payload:
        Map.merge(extra, %{
          widget: payload["widget"],
          op: payload["op"],
          request: payload["id"],
          task: task.id
        })
    }
  end

  # The copy in the task's log, where decisions are looked up. Should it
  # fail, the mark leads to Joseph's record, and it is copied then.
  defp copy(task, joseph_id, payload, decision, reason, result) do
    Sessions.append_event(task.id, %{
      type: "widget_request_decided",
      sender: "session/" <> joseph_id,
      payload: %{
        request: payload["id"],
        widget: payload["widget"],
        op: payload["op"],
        decision: decision,
        reason: reason,
        version: result["version"],
        result: result
      }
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

  # The sessions of Joseph's that began deciding the request.
  defp deciders(session_id, id) do
    Repo.all(
      from e in Event,
        where:
          e.session_id == ^session_id and e.type == "widget_request_deciding" and
            fragment("json_extract(?, '$.request') = ?", e.payload, ^id),
        order_by: [desc: e.seq],
        select: fragment("json_extract(?, '$.joseph')", e.payload)
    )
    |> Enum.uniq()
  end

  defp recorded(joseph_id, id) do
    Repo.one(
      from e in Event,
        where:
          e.session_id == ^joseph_id and
            e.type in ["widget_changed", "widget_request_decided"] and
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

  defp count_nodes(node), do: Joseph.Widgets.Spec.count_nodes(node)
end
