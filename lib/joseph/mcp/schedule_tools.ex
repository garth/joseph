defmodule Joseph.MCP.ScheduleTools do
  @moduledoc """
  Joseph's tools for schedules: `create_schedule`,
  `list_schedules`, `get_schedule`, `pause_schedule` and `delete_schedule`.
  `Joseph.MCP.Tools` lists them with the others and passes their calls
  here.

  Joseph has no clock and no time zone of its own, so these
  tools carry both. A time the user gives is written down as the user
  said it, and the server places it: in the zone the call names, or else
  in the zone of the user's browser (`Joseph.Schedules.Zone.of_user/1`).
  Every result says the time now and each next firing as the clock shows
  it in that zone and in UTC, so Joseph can tell the user when
  something will happen without converting anything.
  """

  alias Joseph.Schedules
  alias Joseph.Schedules.{Schedule, Scheduler, Zone}
  alias Joseph.Secrets
  alias Joseph.Sessions.Session

  @string %{type: "string"}

  @definitions [
    %{
      name: "create_schedule",
      roles: [:coordinator],
      description:
        "Make a schedule: something that happens at a set time, once or again and " <>
          "again, without the user asking each time. Give exactly one of when, at, in " <>
          "and every. " <>
          "Times the user gives are times on their own clock. Pass them as said: " <>
          "\"at nine tonight\" is 21:00, whatever the time is in UTC. Never convert a " <>
          "time to another zone yourself and never work out an offset. The server " <>
          "knows the user's time zone from their browser and uses it. Give time_zone " <>
          "only when the user names a place or a zone (\"21:00 London time\" is " <>
          "time_zone Europe/London). " <>
          "You have no clock. For a time counted from now (\"in two hours\") use in. " <>
          "For a date (\"tomorrow at nine\", \"on Friday\") call list_schedules first: " <>
          "its now says the date and time where the user is. " <>
          "The result gives time_zone, where it came from, and next_run as the user's " <>
          "clock will show it and in UTC. Tell the user next_run.local, with the zone, " <>
          "so that they can see it is what they meant. A schedule keeps its zone: it " <>
          "does not move if the user later travels. " <>
          "If the result is an error that no time zone is known, ask the user which " <>
          "zone they are in and call again with time_zone. " <>
          "A new-session schedule may name a harness, model and effort for the tasks " <>
          "it starts; a model or effort the harness does not take is refused, and " <>
          "nothing is made. On a replace, a model or effort left out is kept, and " <>
          "only null clears it.",
      inputSchema: %{
        type: "object",
        properties: %{
          id: %{
            type: "string",
            description:
              "A short name for the schedule, such as weekly-deps: lower-case letters, " <>
                "digits, - and _."
          },
          prompt: %{
            type: "string",
            description:
              "What each firing sends: the brief of the task it starts, or the message " <>
                "to the session. Write it to be read with no other context."
          },
          when: %{
            type: "string",
            description:
              "For something that repeats by the clock: a cron expression of five " <>
                "fields (minute, hour, day of month, month, day of week) in the " <>
                "schedule's time zone. \"0 21 * * *\" is 21:00 every day and " <>
                "\"30 7 * * MON-FRI\" is 07:30 on weekdays."
          },
          at: %{
            type: "string",
            description:
              "For something that happens once at a time on the clock: the date and " <>
                "time in the schedule's time zone, with no offset, such as " <>
                "2026-12-20T09:00."
          },
          in: %{
            type: "string",
            description:
              "For something that happens once, a length of time from now: a number " <>
                "and s, m, h or d, such as 45m or 2h."
          },
          every: %{
            type: "string",
            description:
              "For something that repeats at a plain interval, whatever the clock " <>
                "says: a number and s, m, h or d, such as 30m or 6h. The first firing " <>
                "is one interval from now."
          },
          time_zone: %{
            type: "string",
            description:
              "The IANA name of the zone that when or at is in, such as " <>
                "Europe/London. Leave it out unless the user names a zone or a place: " <>
                "the zone of the user's browser is used."
          },
          action: %{
            type: "string",
            enum: ["new-session", "send-to-session"],
            description:
              "new-session (the default) starts a task with the prompt as its brief. " <>
                "send-to-session sends the prompt to the session named in session."
          },
          session: %{
            type: "string",
            description:
              "With send-to-session: the name or ID of the session. The word " <>
                "coordinator, the name of your own session, sends the prompt to you as " <>
                "a schedule_fired report, which " <>
                "is how to remind the user of something at a set time."
          },
          workspace: %{
            type: "object",
            description:
              "With new-session: where the task works, as for start_task. For a " <>
                "repository it may name a lane, which every task the schedule starts " <>
                "then takes.",
            properties: %{
              type: %{type: "string", enum: ["scratch", "repo", "named", "none"]},
              repo: @string,
              name: @string,
              branch: @string,
              lane: %{
                type: "string",
                enum: ["branch", "direct"],
                description:
                  "With type repo, as for start_task: branch gives each run a branch " <>
                    "of its own and a pull request, and direct puts each run on the " <>
                    "repository's default branch, one session at a time. Leave it out " <>
                    "and each run takes the lane a task gets there when it names none, " <>
                    "which in a repository of mode mixed is branch. A lane the " <>
                    "repository's git mode does not allow is refused, and nothing is " <>
                    "made. To change the lane later, send the schedule again with " <>
                    "replace true."
              }
            },
            required: ["type"]
          },
          harness: %{
            type: "string",
            description:
              "With new-session: the harness each task the schedule starts runs in, such " <>
                "as claude-code, codex, copilot or opencode, as start_task takes it. Left out, the default " <>
                "harness."
          },
          model: %{
            type: ["string", "null"],
            description:
              "With new-session: the model for each task the schedule starts, such as " <>
                "opus. It must be one the harness takes. The word default is a value " <>
                "like any other: it leaves the choice to the harness. On a new " <>
                "schedule, leave it out and each task takes the configured default, as " <>
                "for start_task. On a replace, leave it out to keep the model the " <>
                "schedule has, and give null (JSON null, not the word) to clear it, " <>
                "so that each task takes the configured default again."
          },
          effort: %{
            type: ["string", "null"],
            description:
              "With new-session: how hard the model of each task the schedule starts " <>
                "thinks, such as high. It must be a level the harness takes. The word " <>
                "default is a value like any other: it leaves the choice to the " <>
                "harness. On a new schedule, leave it out and each task takes the " <>
                "configured default, as for start_task. On a replace, leave it out to " <>
                "keep the effort the schedule has, and give null (JSON null, not the " <>
                "word) to clear it, so that each task takes the configured default again."
          },
          overlap: %{
            type: "string",
            enum: ["skip", "queue", "parallel"],
            description:
              "With new-session: what happens when a firing comes and the task from the " <>
                "one before has not ended. skip (the default) drops the firing. queue and " <>
                "parallel both start the task through the delegation policy, which may " <>
                "make it wait."
          },
          missed: %{
            type: "string",
            enum: ["skip", "run-once", "run-all"],
            description:
              "What happens to firings that came while the server was not running. " <>
                "run-once (the default) fires once when it is back, run-all fires once " <>
                "for each, and skip drops them."
          },
          report: %{
            type: "string",
            enum: ["digest", "interrupt", "silent-unless-attention"],
            description: "How much the user hears of each run. The default is digest."
          },
          replace: %{
            type: "boolean",
            description:
              "True to change a schedule that exists: send the whole schedule again " <>
                "with the same id. Anything you leave out goes back to its default, " <>
                "except model and effort, which keep the values the schedule has " <>
                "unless you give new ones or null to clear them. A schedule changed " <>
                "to send-to-session keeps neither. Without replace an id in use is " <>
                "refused."
          }
        },
        required: ["id", "prompt"]
      }
    },
    %{
      name: "list_schedules",
      roles: [:coordinator],
      description:
        "List the schedules, with each one's time zone and when it runs next and ran " <>
          "last, as the clock shows it in the schedule's zone and in UTC. now is the " <>
          "date and time where the user is, as their browser's time zone has it: use " <>
          "it whenever you need today's date or the time, since you have no clock. " <>
          "A schedule's workspace gives its lane when it names one. model and effort " <>
          "are what its tasks are started with, and null or left out means the " <>
          "configured default. A schedule with a problem cannot start its tasks as " <>
          "things stand, because the git mode of its repository does not allow its " <>
          "lane or its harness is not configured or does not take its model or effort: " <>
          "each firing fails " <>
          "until the schedule, the mode or the harness is changed. " <>
          "problems lists schedule files that are not in use and why. " <>
          "Each schedule gives only the start of its prompt, as prompt_preview, with " <>
          "prompt_chars its full length, and leaves out the fields that are null; " <>
          "get_schedule gives one schedule with its whole prompt and every field.",
      inputSchema: %{type: "object", properties: %{}}
    },
    %{
      name: "get_schedule",
      roles: [:coordinator],
      description:
        "Get one schedule in full, with its whole prompt and everything list_schedules " <>
          "gives for it. Read it before you send a schedule again with replace true, " <>
          "so that you can keep what should stay.",
      inputSchema: %{type: "object", properties: %{id: @string}, required: ["id"]}
    },
    %{
      name: "pause_schedule",
      roles: [:coordinator],
      description:
        "Pause a schedule, so that it does not fire, or start it again with paused " <>
          "false. A schedule that is started again does not make up for the firings " <>
          "it missed while paused.",
      inputSchema: %{
        type: "object",
        properties: %{
          id: @string,
          paused: %{type: "boolean", description: "Defaults to true."}
        },
        required: ["id"]
      }
    },
    %{
      name: "delete_schedule",
      roles: [:coordinator],
      description: "Remove a schedule for good. Tasks it has started are not affected.",
      inputSchema: %{type: "object", properties: %{id: @string}, required: ["id"]}
    }
  ]

  @doc "The tools' definitions, in the shape `Joseph.MCP.Tools` keeps its own."
  def definitions, do: @definitions

  @doc "The names of the tools this module runs."
  def names, do: Enum.map(@definitions, & &1.name)

  @doc """
  Runs one of the tools for `caller`. Returns `{:ok, result}` or
  `{:error, message}`, the message being text for Joseph.
  """
  def run(%Session{} = caller, "create_schedule", args) do
    now = DateTime.utc_now()

    with {:ok, id} <- id(args["id"]),
         :ok <- free(id, args["replace"] == true),
         {:ok, args} <- keep_settings(id, args),
         {:ok, trigger, clock?} <- trigger(args, now),
         {:ok, zone, source} <- zone(caller, args["time_zone"], clock?),
         {:ok, schedule} <- write(id, text(args, trigger, clock? && zone)) do
      Scheduler.plan(now)

      {:ok,
       %{
         schedule: describe(entry(schedule, now), zone, :preview),
         time_zone_source: source(source),
         now: Zone.describe(now, zone)
       }}
    end
  end

  def run(%Session{} = caller, "list_schedules", _args) do
    now = DateTime.utc_now()
    {zone, source} = Zone.of_user(caller)

    {:ok,
     %{
       now: Zone.describe(now, zone),
       user_time_zone: zone,
       user_time_zone_source: source(source),
       schedules: Enum.map(Schedules.overview(now), &describe(&1, zone, :listed)),
       problems: Secrets.masked_strings(Schedules.problems())
     }}
  end

  def run(%Session{} = caller, "pause_schedule", args) do
    paused? = args["paused"] != false

    case Schedules.set(args["id"], "paused", paused?) do
      {:ok, schedule} ->
        now = DateTime.utc_now()
        Scheduler.plan(now)
        {zone, _source} = Zone.of_user(caller)
        {:ok, %{schedule: describe(entry(schedule, now), zone, :preview)}}

      error ->
        refuse(error, args["id"])
    end
  end

  def run(%Session{} = caller, "get_schedule", args) do
    now = DateTime.utc_now()
    {zone, _source} = Zone.of_user(caller)

    case Enum.find(Schedules.overview(now), &(&1.schedule.id == args["id"])) do
      nil -> {:error, "no schedule is called #{args["id"]}"}
      entry -> {:ok, %{now: Zone.describe(now, zone), schedule: describe(entry, zone, :full)}}
    end
  end

  def run(%Session{}, "delete_schedule", args) do
    case Schedules.delete(args["id"]) do
      :ok -> {:ok, %{deleted: args["id"]}}
      error -> refuse(error, args["id"])
    end
  end

  defp id(id) do
    if Schedule.valid_id?(id),
      do: {:ok, id},
      else:
        {:error,
         "#{inspect(id)} cannot be a schedule's id: use lower-case letters, digits, - " <>
           "and _, starting with a letter or a digit"}
  end

  defp free(id, replace?) do
    if replace? or Schedules.get(id) == nil,
      do: :ok,
      else:
        {:error,
         "a schedule called #{id} exists. Choose another id, or send it again with " <>
           "replace true to change it."}
  end

  # On a replace, a model or effort the call leaves out is the one the
  # schedule has: only null in the call clears it. Every other key left
  # out goes back to its default. A schedule that is to send a message
  # takes neither, so nothing is kept for one. A kept value the harness
  # the schedule is to have does not take is refused here, in words that
  # say it was kept, rather than as if the call had named it.
  defp keep_settings(id, %{"replace" => true} = args) do
    case {Schedules.get(id), args["action"] || "new-session"} do
      {%Schedule{action: "new-session"} = old, "new-session"} ->
        kept =
          for {key, value} <- [{"model", old.model}, {"effort", old.effort}],
              value != nil,
              not Map.has_key?(args, key),
              do: {key, value}

        with :ok <- kept_allowed(kept, args["harness"]), do: {:ok, Map.merge(args, Map.new(kept))}

      _none_or_a_message ->
        {:ok, args}
    end
  end

  defp keep_settings(_id, args), do: {:ok, args}

  defp kept_allowed([], _harness), do: :ok

  defp kept_allowed(kept, harness) do
    harness = if is_binary(harness), do: harness, else: Schedules.default_harness()
    setting = fn key -> kept |> List.keyfind(key, 0, {key, nil}) |> elem(1) end

    case Joseph.Harness.check(
           harness,
           Joseph.Harness.setting(setting.("model")),
           Joseph.Harness.setting(setting.("effort"))
         ) do
      {:error, {:unsupported, what, _name, value, _options} = reason} ->
        {:error,
         "nothing was changed: the schedule has #{what} #{value}, which a replace keeps " <>
           "when it leaves #{what} out, and " <>
           (reason |> Joseph.Harness.refusal() |> String.trim_trailing(".")) <>
           ". Give a #{what} that harness takes, or #{what} null to clear it."}

      # An unknown harness is refused with the rest of the schedule.
      _ok_or_unknown ->
        :ok
    end
  end

  # The front matter line for when the schedule fires, and whether it
  # names a time on the clock, which needs a zone.
  defp trigger(args, now) do
    case for key <- ~w(when at in every), args[key] != nil, do: {key, args[key]} do
      [{"when", cron}] when is_binary(cron) ->
        {:ok, "when: " <> Jason.encode!(cron), true}

      [{"at", at}] when is_binary(at) ->
        if String.ends_with?(at, "Z"),
          do: {:ok, "at: " <> Jason.encode!(at), false},
          else: {:ok, "at: " <> Jason.encode!(at), true}

      [{"in", length}] ->
        with {:ok, seconds} <- seconds(length) do
          at = now |> DateTime.add(seconds, :second) |> Zone.to_utc() |> DateTime.to_iso8601()
          {:ok, "at: " <> Jason.encode!(at), false}
        end

      [{"every", every}] when is_binary(every) ->
        {:ok, "every: " <> Jason.encode!(every), false}

      [] ->
        {:error, "give one of when, at, in and every, to say when the schedule fires"}

      [_one] ->
        {:error, "when, at, in and every are text"}

      several ->
        {:error, "give only one of #{Enum.map_join(several, ", ", &elem(&1, 0))}"}
    end
  end

  @units %{"s" => 1, "m" => 60, "h" => 3600, "d" => 86_400}

  defp seconds(length) do
    with true <- is_binary(length),
         [_, number, unit] <- Regex.run(~r/\A(\d{1,6})([smhd])\z/, length),
         seconds when seconds > 0 <- String.to_integer(number) * @units[unit] do
      {:ok, seconds}
    else
      _ -> {:error, "in must be a length of time such as 45m or 2h, not #{inspect(length)}"}
    end
  end

  defp zone(_caller, zone, _clock?) when is_binary(zone) do
    if Zone.valid?(zone),
      do: {:ok, zone, :given},
      else:
        {:error,
         "#{inspect(zone)} is not a time zone in the IANA database. Names look like " <>
           "Europe/London or America/Toronto. Nothing was made."}
  end

  defp zone(caller, _none, clock?) do
    case Zone.of_user(caller) do
      {_utc, :none} when clock? ->
        {:error,
         "No time zone is known for the user: no browser of theirs has reported one " <>
           "yet. Nothing was made. Ask the user which time zone they mean, and call " <>
           "again with time_zone."}

      {zone, source} ->
        {:ok, zone, source}
    end
  end

  defp source(:given), do: "given in the call"
  defp source(:message_device), do: "the browser the user's last message came from"
  defp source(:last_report), do: "the browser that reported its time zone most recently"

  defp source(:configured),
    do: "the server's configured default, since no browser has reported a time zone"

  defp source(:none), do: "none known, so UTC"

  # The whole file. Every value from the call is written as a JSON string
  # or object, which YAML reads as it stands, so nothing in it can add a
  # key of its own.
  defp text(args, trigger, zone) do
    lines =
      [trigger] ++
        if(zone, do: ["tz: " <> Jason.encode!(zone)], else: []) ++
        for key <- ~w(action session workspace harness model effort overlap missed report),
            args[key] != nil,
            do: "#{key}: " <> Jason.encode!(args[key])

    "---\n" <> Enum.join(lines, "\n") <> "\n---\n" <> String.trim(args["prompt"]) <> "\n"
  end

  defp write(id, text) do
    with {:error, _} = error <- Schedules.write(id, text), do: refuse(error, id)
  end

  defp refuse({:error, {:invalid_schedule, problems}}, _id),
    do: {:error, "that is not a schedule, and nothing was made: " <> Enum.join(problems, "; ")}

  defp refuse({:error, :not_found}, id), do: {:error, "no schedule is called #{id}"}

  defp refuse({:error, {:file, path, reason}}, _id) when is_atom(reason),
    do: {:error, "#{path}: #{:file.format_error(reason)}"}

  defp refuse({:error, other}, _id), do: {:error, inspect(other)}

  defp entry(schedule, now) do
    Enum.find(Schedules.overview(now), &(&1.schedule.id == schedule.id)) ||
      %{schedule: schedule, next_run_at: nil, last_run_at: nil, last_outcome: nil}
  end

  # A schedule that names times on the clock is described in its own
  # zone. One that does not has no zone, and its instants are said in the
  # user's. It is masked, its prompt on its own: an earlier conversation
  # may have written it, nothing refuses a secret in a schedule's file,
  # and the last outcome can quote the file, such as the name of a
  # session that is not there. Only
  # get_schedule gives the whole prompt; the other tools give its start,
  # since a list of every prompt in full fills Joseph's context.
  defp describe(%{schedule: %Schedule{} = schedule} = entry, user_zone, prompt) do
    {trigger, zone} = trigger_and_zone(schedule)
    said_in = zone || user_zone

    %{
      id: schedule.id,
      time_zone: zone,
      action: schedule.action,
      session: schedule.session,
      workspace: schedule.workspace,
      harness: schedule.harness,
      model: schedule.model,
      effort: schedule.effort,
      overlap: schedule.overlap,
      missed: schedule.missed,
      report: schedule.report,
      paused: schedule.paused,
      next_run: entry.next_run_at && Zone.describe(entry.next_run_at, said_in),
      last_run: entry.last_run_at && Zone.describe(entry.last_run_at, said_in),
      last_outcome: entry.last_outcome,
      problem: entry[:problem]
    }
    |> Map.merge(trigger)
    |> Secrets.masked_strings()
    |> Map.merge(prompt(Secrets.masked_strings(schedule.prompt), prompt))
    |> without_nulls(prompt)
  end

  # list_schedules leaves out the fields that are null, which say nothing
  # in a list of many schedules. One schedule is given whole.
  defp without_nulls(described, :listed),
    do: Map.reject(described, fn {_key, value} -> is_nil(value) end)

  defp without_nulls(described, _mode), do: described

  @preview 120

  defp prompt(text, :full), do: %{prompt: text}

  defp prompt(text, mode) when mode in [:preview, :listed] and is_binary(text) do
    flat = text |> String.split() |> Enum.join(" ")

    preview =
      if String.length(flat) > @preview,
        do: String.slice(flat, 0, @preview) <> "…",
        else: flat

    %{prompt_preview: preview, prompt_chars: String.length(text)}
  end

  defp prompt(_text, _mode), do: %{prompt_preview: nil, prompt_chars: 0}

  defp trigger_and_zone(%Schedule{trigger: {:cron, cron}, tz: zone}), do: {%{when: cron}, zone}

  defp trigger_and_zone(%Schedule{trigger: {:every, seconds}}),
    do: {%{every: Schedules.interval(seconds)}, nil}

  defp trigger_and_zone(%Schedule{trigger: {:at, %DateTime{} = at}}),
    do: {%{at: DateTime.to_iso8601(at)}, nil}

  defp trigger_and_zone(%Schedule{trigger: {:at, at}, tz: zone}),
    do: {%{at: NaiveDateTime.to_iso8601(at)}, zone}
end
