defmodule Joseph.UsageTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Usage
  alias Joseph.Usage.{ClaudeCode, Hit, Window}

  @fixtures Path.expand("../support/fixtures/usage", __DIR__)
  @now ~U[2026-12-11 08:00:00Z]

  defp reading(attrs) do
    Map.merge(
      %{
        key: "seven_day",
        label: "Weekly",
        model: nil,
        window_minutes: 10_080,
        used_percent: 65.0,
        resets_at: ~U[2026-12-14 02:00:00Z],
        observed_at: ~U[2026-12-11 07:00:00Z],
        source: "status_line",
        plan: nil
      },
      Map.new(attrs)
    )
  end

  defp window(harness, key) do
    Usage.snapshot(@now)
    |> Enum.find(&(&1.harness == harness))
    |> Map.fetch!(:windows)
    |> Enum.find(&(&1.key == key))
  end

  describe "record/3" do
    test "keeps a window's figure, when it resets, when it was seen and its source" do
      Usage.subscribe()
      assert Usage.record("claude-code", [reading([])]) == 1
      assert_receive :usage_changed

      assert [%Window{} = row] = Usage.windows("claude-code")
      assert row.used_percent == 65.0
      assert row.resets_at == ~U[2026-12-14 02:00:00Z]
      assert row.observed_at == ~U[2026-12-11 07:00:00.000000Z]
      assert row.source == "status_line"
    end

    test "a newer reading takes the place of an older one, whatever its source" do
      Usage.record("claude-code", [reading([])])

      newer =
        reading(
          used_percent: 71.5,
          observed_at: ~U[2026-12-11 07:30:00Z],
          source: "usage_cache",
          plan: "Ultra"
        )

      assert Usage.record("claude-code", [newer]) == 1
      assert [%Window{used_percent: 71.5, source: "usage_cache", plan: "Ultra"}] = Usage.windows()
    end

    test "an older reading, or the same one again, changes nothing and is not announced" do
      Usage.record("claude-code", [reading(plan: "Ultra")])
      Usage.subscribe()

      assert Usage.record("claude-code", [reading([])]) == 0

      older = reading(used_percent: 10.0, observed_at: ~U[2026-12-11 06:00:00Z])
      assert Usage.record("claude-code", [older]) == 0

      refute_receive :usage_changed, 20
      assert [%Window{used_percent: 65.0, plan: "Ultra"}] = Usage.windows()
    end

    test "a source that does not know the plan leaves the plan that is known" do
      Usage.record("claude-code", [reading(plan: "Ultra", source: "usage_cache")])
      Usage.record("claude-code", [reading(observed_at: ~U[2026-12-11 07:10:00Z])])

      assert [%Window{plan: "Ultra", source: "status_line"}] = Usage.windows()
    end

    test "each harness has its own windows" do
      Usage.record("claude-code", [reading([])])
      Usage.record("codex", [reading(used_percent: 4.0, source: "app_server")])

      assert window("claude-code", "seven_day").used_percent == 65.0
      assert window("codex", "seven_day").used_percent == 4.0
    end

    test "a full reading removes the windows its sources gave before and no longer give" do
      Usage.record("codex", [
        reading(key: "thirty_day", label: "30-day", source: "rollout", plan: "free"),
        reading(key: "kept", label: "Kept", source: "status_line")
      ])

      at = ~U[2026-12-11 07:30:00Z]

      assert Usage.record(
               "codex",
               [
                 reading(key: "five_hour", label: "5-hour", source: "app_server", observed_at: at)
               ],
               replaces: ["app_server", "rollout"],
               observed_at: at
             ) == 2

      assert Enum.map(Usage.windows("codex"), & &1.key) == ["five_hour", "kept"]
    end

    test "a full reading leaves a window that was seen after it" do
      Usage.record("codex", [reading(source: "rollout", observed_at: ~U[2026-12-11 07:45:00Z])])

      at = ~U[2026-12-11 07:30:00Z]
      Usage.record("codex", [], replaces: ["app_server", "rollout"], observed_at: at)

      assert [%Window{key: "seven_day"}] = Usage.windows("codex")
    end
  end

  describe "snapshot/1" do
    test "lists every configured harness, with or without figures" do
      assert [%{harness: "claude-code", name: "Claude", plan: nil, windows: [], hits: []}] =
               Usage.snapshot(@now)
    end

    test "gives what is used and left, the time to the reset and the figure's age" do
      Usage.record("claude-code", [reading([])])

      assert %{
               state: :current,
               used_percent: 65.0,
               left_percent: 35.0,
               resets_in: 237_600,
               age: 3600,
               source: "status_line"
             } = window("claude-code", "seven_day")
    end

    test "a window whose reset has passed has no figure, only what it was" do
      Usage.record("claude-code", [reading(resets_at: ~U[2026-12-11 07:59:00Z])])

      assert %{
               state: :reset,
               used_percent: nil,
               left_percent: nil,
               last_used_percent: 65.0,
               resets_in: nil
             } = window("claude-code", "seven_day")
    end

    test "puts the short windows first and the whole plan before one model" do
      Usage.record("claude-code", [
        reading(key: "seven_day:fable", label: "Weekly · Fable", model: "fable"),
        reading([]),
        reading(key: "five_hour", label: "5-hour", window_minutes: 300)
      ])

      [%{windows: windows}] = Usage.snapshot(@now)
      assert Enum.map(windows, & &1.key) == ["five_hour", "seven_day", "seven_day:fable"]
    end

    test "the plan is the one seen last" do
      Usage.record("codex", [
        reading(key: "thirty_day", plan: "free", observed_at: ~U[2026-12-10 07:00:00Z]),
        reading(key: "five_hour", plan: "plus")
      ])

      assert %{plan: "plus"} = Enum.find(Usage.snapshot(@now), &(&1.harness == "codex"))
    end
  end

  describe "a turn that fails on a limit" do
    setup do
      stop_sessions_on_exit()
      %{session: create_session(%{name: "big-refactor", harness: "claude-code", model: "fable"})}
    end

    test "is kept as a hit, with the task and its model", %{session: session} do
      Usage.subscribe()
      failure = %{error: "rate_limit", message: "API Error: Rate limit reached"}

      assert {:limit, usage} = Usage.note_failure(session, failure)
      assert_receive :usage_changed

      assert %{harness: "claude-code", windows: [], recent_limit_hits: [hit]} = usage

      assert %{model: "fable", task: "big-refactor", message: "API Error: Rate limit reached"} =
               hit

      assert %{limit: nil, resets_at: nil} = hit
      assert hit.task_id == session.id

      assert [%{hits: [%Hit{error: "rate_limit", session_name: "big-refactor"}]}] =
               Usage.snapshot()
    end

    test "a message that names the limit and its reset fills in that window", %{
      session: session
    } do
      message = "You've hit your Fable limit · resets Dec 13, 9pm (America/New_York)"

      Usage.record("claude-code", [
        reading(key: "seven_day:fable", model: "fable", used_percent: 98.1, source: "usage_cache")
      ])

      assert {:limit, usage} =
               Usage.note_failure(session, %{error: "rate_limit", message: message}, @now)

      assert [%{limit: "Fable", resets_at: "2026-12-14T02:00:00Z", message: ^message}] =
               usage.recent_limit_hits

      assert [
               %{
                 window: "seven_day:fable",
                 model: "fable",
                 used_percent: 100.0,
                 resets_at: "2026-12-14T02:00:00Z",
                 source: "limit_message"
               }
             ] = usage.windows
    end

    test "a limit the message gives no window for is kept as a hit alone", %{session: session} do
      message = "You've hit your monthly spend limit"

      assert {:limit, usage} =
               Usage.note_failure(session, %{error: "rate_limit", message: message})

      assert %{windows: [], recent_limit_hits: [%{limit: "monthly spend"}]} = usage
    end

    test "comes with the plan's windows as they stand", %{session: session} do
      Usage.record("claude-code", [reading(observed_at: DateTime.utc_now(), used_percent: 100.0)])

      assert {:limit,
              %{windows: [%{window: "seven_day", used_percent: 100.0, left_percent: +0.0}]}} =
               Usage.note_failure(session, %{error: "rate_limit", message: "limit"})
    end

    test "a session with no harness is passed over" do
      session = create_session(%{name: "no-harness"})
      assert Usage.note_failure(session, %{error: "rate_limit", message: "limit"}) == :ok
    end

    test "any other error is not a hit", %{session: session} do
      assert Usage.note_failure(session, %{error: "server_error", message: "500"}) == :ok
      assert Usage.note_failure(session, %{error: nil, message: nil}) == :ok
      assert Repo.all(Hit) == []
    end

    test "a hit is shown for a week" do
      for {days, name} <- [{1, "recent"}, {8, "old"}] do
        Repo.insert!(%Hit{
          harness: "codex",
          session_name: name,
          inserted_at: DateTime.add(@now, -days, :day) |> Map.put(:microsecond, {0, 6})
        })
      end

      assert %{hits: [%Hit{session_name: "recent"}]} =
               Enum.find(Usage.snapshot(@now), &(&1.harness == "codex"))
    end

    test "each harness has its own names for a limit" do
      assert Usage.limit_error?("claude-code", %{error: "rate_limit", message: ""})
      refute Usage.limit_error?("claude-code", %{error: "billing_error", message: "rate limit"})

      assert Usage.limit_error?("codex", %{error: "usage_limit_exceeded", message: ""})
      assert Usage.limit_error?("codex", %{error: "usageLimitExceeded", message: ""})
      assert Usage.limit_error?("codex", %{error: "rate_limit_exceeded", message: ""})
      assert Usage.limit_error?("codex", %{error: nil, message: "You've hit your usage limit."})
      refute Usage.limit_error?("codex", %{error: "model_not_found", message: "usage limit"})
      refute Usage.limit_error?("codex", %{error: %{"http" => 500}, message: "broken"})
    end
  end

  describe "for_agent/1" do
    test "gives the windows in plain terms, with what each source is" do
      Usage.record("claude-code", [
        reading(plan: "Ultra"),
        reading(
          key: "seven_day:fable",
          label: "Weekly · Fable",
          model: "fable",
          used_percent: 98.1,
          source: "usage_cache",
          observed_at: ~U[2026-12-11 04:56:00Z]
        )
      ])

      assert %{now: "2026-12-11T08:00:00Z", harnesses: [claude], sources: sources} =
               Usage.for_agent(@now)

      assert %{harness: "claude-code", plan: "Ultra", windows: [weekly, fable]} = claude

      assert weekly == %{
               window: "seven_day",
               label: "Weekly",
               model: nil,
               used_percent: 65.0,
               left_percent: 35.0,
               resets_at: "2026-12-14T02:00:00Z",
               resets_in_minutes: 3960,
               observed_at: "2026-12-11T07:00:00Z",
               age_minutes: 60,
               source: "status_line"
             }

      assert %{model: "fable", used_percent: 98.1, age_minutes: 184, source: "usage_cache"} =
               fable

      assert Map.keys(sources) == ["status_line", "usage_cache"]
      assert sources["usage_cache"] =~ "Nothing documents it"
      assert {:ok, _json} = Jason.encode(Usage.for_agent(@now))
    end

    test "says so when a window has reset since it was seen" do
      Usage.record("codex", [reading(resets_at: ~U[2026-12-11 07:30:00Z], source: "rollout")])

      %{harnesses: harnesses} = Usage.for_agent(@now)
      assert %{windows: [window]} = Enum.find(harnesses, &(&1.harness == "codex"))
      assert %{used_percent: nil, left_percent: nil, note: note} = window
      assert note =~ "reset at 2026-12-11T07:30:00Z"
      assert note =~ "65% used then"
    end
  end

  describe "collect/1" do
    setup do
      root = Path.join(System.tmp_dir!(), "joseph-usage-#{System.unique_integer([:positive])}")
      runtime = Path.join(root, "runtime")
      File.mkdir_p!(Path.join(runtime, "a-session"))

      File.cp!(
        Path.join(@fixtures, "status_line.json"),
        Path.join([runtime, "a-session", ClaudeCode.status_file()])
      )

      File.cp!(Path.join(@fixtures, "claude.json"), Path.join(root, ".claude.json"))

      sessions = Path.join(root, "codex/sessions/2026/12/11")
      File.mkdir_p!(sessions)
      File.cp!(Path.join(@fixtures, "rollout.jsonl"), Path.join(sessions, "rollout-2026-x.jsonl"))

      harnesses = Application.get_env(:joseph, :harnesses)
      paths = Application.get_env(:joseph, :paths)
      claude = Application.get_env(:joseph, Joseph.Harness.ClaudeCode)
      codex = Application.get_env(:joseph, Joseph.Harness.Codex)

      Application.put_env(:joseph, :paths, Keyword.put(paths, :runtime, runtime))

      Application.put_env(
        :joseph,
        Joseph.Harness.ClaudeCode,
        Keyword.put(claude || [], :config_file, Path.join(root, ".claude.json"))
      )

      Application.put_env(
        :joseph,
        Joseph.Harness.Codex,
        Keyword.put(codex || [], :home, Path.join(root, "codex"))
      )

      on_exit(fn ->
        Application.put_env(:joseph, :harnesses, harnesses)
        Application.put_env(:joseph, :paths, paths)

        for {key, value} <- [{Joseph.Harness.ClaudeCode, claude}, {Joseph.Harness.Codex, codex}] do
          if value,
            do: Application.put_env(:joseph, key, value),
            else: Application.delete_env(:joseph, key)
        end

        File.rm_rf!(root)
      end)

      :ok
    end

    test "reads nothing while the harnesses are stand-ins" do
      assert Usage.collect() == 0
      assert Usage.windows() == []
    end

    test "reads the sources of each real harness and keeps the newest of each window" do
      Application.put_env(:joseph, :harnesses, %{
        "claude-code" => Joseph.Harness.ClaudeCode,
        "codex" => Joseph.Harness.Codex
      })

      assert Usage.collect(app_server: false) == 5

      rows = Map.new(Usage.windows(), &{{&1.harness, &1.key}, &1})

      # The status line file was written just now, which is after the cache
      # was fetched, so its weekly figure is the one kept.
      assert %Window{used_percent: 65.0, source: "status_line"} =
               rows[{"claude-code", "seven_day"}]

      assert %{plan: "Ultra"} = Enum.find(Usage.snapshot(), &(&1.harness == "claude-code"))

      assert %Window{used_percent: 23.5, source: "status_line"} =
               rows[{"claude-code", "five_hour"}]

      assert %Window{used_percent: 98.1, source: "usage_cache", model: "fable"} =
               rows[{"claude-code", "seven_day:fable"}]

      assert %Window{used_percent: 3.0, source: "rollout", plan: "plus"} =
               rows[{"codex", "five_hour"}]

      assert %Window{used_percent: 1.0} = rows[{"codex", "seven_day"}]

      # Nothing has changed, so a second reading writes nothing.
      assert Usage.collect(app_server: false) == 0
    end
  end
end
