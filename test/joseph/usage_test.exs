defmodule Joseph.UsageTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Usage
  alias Joseph.Usage.{ClaudeCode, Hit, Source, Window}

  @fixtures Path.expand("../support/fixtures/usage", __DIR__)
  @now ~U[2026-12-11 08:00:00Z]

  defp reading(attrs \\ []) do
    Map.merge(
      %{
        key: "seven_day",
        label: "Weekly",
        model: nil,
        window_minutes: 10_080,
        used_percent: 65.0,
        resets_at: ~U[2026-12-14 02:00:00Z]
      },
      Map.new(attrs)
    )
  end

  defp answer(at, readings, attrs \\ []),
    do: Map.merge(%{observed_at: at, readings: readings}, Map.new(attrs))

  defp harness(name, now \\ @now), do: Enum.find(Usage.snapshot(now), &(&1.harness == name))

  defp window(name, key, now \\ @now) do
    name |> harness(now) |> Map.fetch!(:windows) |> Enum.find(&(&1.key == key))
  end

  defp hit(session, message, at) do
    Usage.note_failure(session, %{error: "rate_limit", message: message}, at)
  end

  describe "record/3" do
    test "keeps a source's answer: its windows, when it was taken, its account and plan" do
      Usage.subscribe()

      assert Usage.record(
               "codex",
               "app_server",
               answer(~U[2026-12-11 07:00:00Z], [reading()],
                 account: "acct-1",
                 plan: "plus",
                 allowed: true
               )
             )

      assert_receive :usage_changed

      assert [%Window{source: "app_server", used_percent: 65.0} = row] = Usage.windows("codex")
      assert row.resets_at == ~U[2026-12-14 02:00:00Z]
      assert row.observed_at == ~U[2026-12-11 07:00:00.000000Z]

      assert [%Source{account: "acct-1", plan: "plus", allowed: true, error: nil}] =
               Usage.source_states("codex")
    end

    test "a source's next answer replaces all of its windows, and no other source's" do
      Usage.record("codex", "rollout", answer(~U[2026-12-11 07:00:00Z], [reading(key: "k")]))

      Usage.record(
        "codex",
        "app_server",
        answer(~U[2026-12-11 07:00:00Z], [reading(), reading(key: "five_hour")])
      )

      Usage.record(
        "codex",
        "app_server",
        answer(~U[2026-12-11 07:30:00Z], [reading(used_percent: 70.0)])
      )

      assert [{"app_server", "seven_day", 70.0}, {"rollout", "k", 65.0}] =
               Enum.map(Usage.windows("codex"), &{&1.source, &1.key, &1.used_percent})
    end

    test "an older answer, or the same one again, changes nothing and is not announced" do
      Usage.record("claude-code", "status_line", answer(~U[2026-12-11 07:00:00Z], [reading()]))
      Usage.subscribe()

      refute Usage.record(
               "claude-code",
               "status_line",
               answer(~U[2026-12-11 07:00:00Z], [reading()])
             )

      refute Usage.record(
               "claude-code",
               "status_line",
               answer(~U[2026-12-11 06:00:00Z], [reading(used_percent: 10.0)])
             )

      refute_receive :usage_changed, 20
      assert [%Window{used_percent: 65.0}] = Usage.windows()
    end

    # Review 2: a 21% reading followed by 43% within the same second of
    # the status file's time left 21% stored.
    test "an answer taken in the same second with other figures replaces the stored one" do
      at = ~U[2026-12-11 07:00:00Z]
      Usage.record("claude-code", "status_line", answer(at, [reading(used_percent: 21.0)]))

      assert Usage.record("claude-code", "status_line", answer(at, [reading(used_percent: 43.0)]))
      assert [%Window{used_percent: 43.0}] = Usage.windows()
    end

    test "a failure is kept with its kind, leaves the answer, and an answer clears it" do
      Usage.record("codex", "app_server", answer(~U[2026-12-11 07:00:00Z], [reading()]))
      Usage.subscribe()

      assert Usage.record_failure("codex", "app_server", :timeout, @now)
      assert_receive :usage_changed
      refute Usage.record_failure("codex", "app_server", :timeout, DateTime.add(@now, 60))

      assert [%Source{error: "timeout", error_at: since}] = Usage.source_states("codex")
      assert DateTime.compare(since, @now) == :eq
      assert [%Window{used_percent: 65.0}] = Usage.windows("codex")
      assert [%{source: "app_server", error: "timeout"}] = harness("codex").errors

      Usage.record("codex", "app_server", answer(~U[2026-12-11 07:00:00Z], [reading()]))
      assert [%Source{error: nil}] = Usage.source_states("codex")
    end

    test "names an error's kind and never its message" do
      assert Usage.describe(:timeout) == "timeout"
      assert Usage.describe({:exited, 3}) == "exited 3"
      assert Usage.describe({:rpc_error, -32_600}) == "rpc_error -32600"
      assert Usage.describe(Jason.DecodeError) == "Jason.DecodeError"
      assert Usage.describe(%{"message" => "secret"}) == "error"
    end
  end

  describe "the snapshot's rules" do
    test "the newest figure whose window has not reset wins, from whichever source" do
      Usage.record(
        "claude-code",
        "usage_cache",
        answer(~U[2026-12-11 07:30:00Z], [reading(used_percent: 61.5)])
      )

      Usage.record("claude-code", "status_line", answer(~U[2026-12-11 07:00:00Z], [reading()]))

      assert %{state: :current, used_percent: 61.5, source: "usage_cache"} =
               window("claude-code", "seven_day")

      Usage.record(
        "claude-code",
        "status_line",
        answer(~U[2026-12-11 07:40:00Z], [reading(used_percent: 70.0)])
      )

      assert %{used_percent: 70.0, source: "status_line"} = window("claude-code", "seven_day")
    end

    # Review 2: two back-to-back 30-minute periods, with 90% and then 1%,
    # left an expired window and threw the lower figure away.
    test "windows of any length are never merged across periods" do
      half_hour = [key: "30m", label: "30-minute", window_minutes: 30]

      Usage.record(
        "codex",
        "app_server",
        answer(~U[2026-12-11 07:40:00Z], [
          reading(half_hour ++ [used_percent: 90.0, resets_at: ~U[2026-12-11 07:50:00Z]])
        ])
      )

      Usage.record(
        "codex",
        "rollout",
        answer(~U[2026-12-11 07:55:00Z], [
          reading(half_hour ++ [used_percent: 1.0, resets_at: ~U[2026-12-11 08:20:00Z]])
        ])
      )

      assert %{state: :current, used_percent: 1.0, source: "rollout"} = window("codex", "30m")
    end

    # Review 2: an account switch on the same tier kept the first
    # account's 90%.
    test "a new account's figures take the place of the old one's, and the change is shown" do
      Usage.record(
        "codex",
        "app_server",
        answer(~U[2026-12-11 07:00:00Z], [reading(used_percent: 90.0)],
          account: "a",
          plan: "plus"
        )
      )

      Usage.record(
        "codex",
        "app_server",
        answer(~U[2026-12-11 07:30:00Z], [reading(used_percent: 10.0)],
          account: "b",
          plan: "plus"
        )
      )

      assert %{account_changed_at: changed, windows: [%{used_percent: 10.0}]} = harness("codex")
      assert DateTime.compare(changed, ~U[2026-12-11 07:30:00Z]) == :eq
      assert %{account_changed_at: "2026-12-11T07:30:00Z"} = agent("codex")

      # A week later the change is old news.
      assert %{account_changed_at: nil} = harness("codex", DateTime.add(@now, 8, :day))
    end

    test "an answer about another account or plan than the newest is left out" do
      Usage.record(
        "codex",
        "rollout",
        answer(~U[2026-12-11 07:00:00Z], [reading(key: "pro_only", used_percent: 40.0)],
          plan: "pro"
        )
      )

      Usage.record(
        "codex",
        "app_server",
        answer(~U[2026-12-11 07:30:00Z], [reading()], account: "a", plan: "plus")
      )

      assert %{plan: "plus", windows: [%{key: "seven_day"}]} = harness("codex")
    end

    # Review 2: after a Free answer from the app server, an older rollout
    # with no plan brought the five-hour window back.
    test "a window a full answer leaves out is gone, whatever older source gave it" do
      Usage.record(
        "codex",
        "rollout",
        answer(~U[2026-12-11 07:00:00Z], [
          reading(key: "five_hour", label: "5-hour", window_minutes: 300),
          reading(key: "codex_astra:seven_day", model: "gpt-6.2-astra")
        ])
      )

      free =
        reading(key: "thirty_day", label: "30-day", window_minutes: 43_200, used_percent: 2.0)

      Usage.record(
        "codex",
        "app_server",
        answer(~U[2026-12-11 07:30:00Z], [free], plan: "free")
      )

      assert %{plan: "free", windows: [%{key: "thirty_day"}]} = harness("codex")

      # A rollout taken after the answer is news, and counts.
      Usage.record(
        "codex",
        "rollout",
        answer(~U[2026-12-11 07:45:00Z], [
          reading(key: "five_hour", label: "5-hour", window_minutes: 300)
        ])
      )

      assert ["five_hour", "thirty_day"] = Enum.map(harness("codex").windows, & &1.key)
    end

    test "a window whose reset has passed has no figure, only what it was" do
      Usage.record(
        "claude-code",
        "status_line",
        answer(~U[2026-12-11 07:00:00Z], [reading(resets_at: ~U[2026-12-11 07:59:00Z])])
      )

      assert %{state: :reset, used_percent: nil, left_percent: nil, last_used_percent: 65.0} =
               window("claude-code", "seven_day")
    end

    # Review 2: a figure with no reset counted as current for the whole
    # window's length and was offered as the least used.
    test "a figure with no reset is uncertain, and certainly over after the window's length" do
      Usage.record(
        "codex",
        "app_server",
        answer(~U[2026-12-11 07:00:00Z], [
          reading(key: "five_hour", label: "5-hour", window_minutes: 300, resets_at: nil)
        ])
      )

      assert %{state: :uncertain, used_percent: 65.0, resets_at: nil, resets_by: by} =
               window("codex", "five_hour")

      assert by == ~U[2026-12-11 12:00:00.000000Z]

      assert %{state: "uncertain", resets_by: "2026-12-11T12:00:00Z", note: note} =
               agent_window("codex", "five_hour")

      assert note =~ "may have reset since"
      assert note =~ "neither the least nor the most"

      assert %{state: :reset} = window("codex", "five_hour", ~U[2026-12-11 12:00:00Z])
    end

    test "puts the short windows first and the whole plan before one model" do
      Usage.record(
        "claude-code",
        "usage_cache",
        answer(~U[2026-12-11 07:00:00Z], [
          reading(key: "seven_day:fable", label: "Weekly · Fable", model: "fable"),
          reading(),
          reading(key: "five_hour", label: "5-hour", window_minutes: 300)
        ])
      )

      assert ["five_hour", "seven_day", "seven_day:fable"] =
               Enum.map(harness("claude-code").windows, & &1.key)
    end

    test "lists every configured harness, with or without figures" do
      assert [%{harness: "claude-code", name: "Claude", plan: nil, windows: [], hits: []}] =
               Usage.snapshot(@now)
    end

    # Review 2: ordinaryUsageAllowed false was thrown away.
    test "says when Codex says the account may not use its allowance" do
      Usage.record(
        "codex",
        "app_server",
        answer(~U[2026-12-11 07:00:00Z], [reading(used_percent: 4.0)], allowed: false)
      )

      assert %{allowed: false, windows: [%{used_percent: 4.0}]} = harness("codex")
      assert %{ordinary_usage_allowed: false} = agent("codex")
    end
  end

  describe "a limit that was hit" do
    setup do
      stop_sessions_on_exit()
      %{session: create_session(%{name: "worker", harness: "claude-code", model: "fable"})}
    end

    # Review 2: a 9% status reading a second after a hit with a confirmed
    # 09:00 reset took its place at once.
    test "holds the window at 100% until the reset its message gave", %{session: session} do
      hit(session, "You've hit your session limit · resets 9am (UTC)", @now)

      Usage.record(
        "claude-code",
        "status_line",
        answer(DateTime.add(@now, 1), [
          reading(
            key: "five_hour",
            label: "5-hour",
            window_minutes: 300,
            used_percent: 9.0,
            resets_at: ~U[2026-12-11 11:00:00Z]
          )
        ])
      )

      assert %{
               state: :current,
               used_percent: 100.0,
               resets_at: ~U[2026-12-11 09:00:00Z],
               source: "limit_message"
             } = window("claude-code", "five_hour", DateTime.add(@now, 2))

      assert %{used_percent: 100.0} = window("claude-code", "five_hour", ~U[2026-12-11 08:59:59Z])

      assert %{used_percent: 9.0, source: "status_line"} =
               window("claude-code", "five_hour", ~U[2026-12-11 09:00:01Z])
    end

    test "with no reset in the message, takes the reset of a figure from that period", %{
      session: session
    } do
      Usage.record(
        "claude-code",
        "usage_cache",
        answer(~U[2026-12-11 07:00:00Z], [
          reading(
            key: "seven_day:fable",
            label: "Weekly · Fable",
            model: "fable",
            used_percent: 98.1
          )
        ])
      )

      hit(session, "You've hit your Fable limit", @now)

      assert %{
               state: :current,
               used_percent: 100.0,
               resets_at: ~U[2026-12-14 02:00:00Z],
               source: "limit_message"
             } = window("claude-code", "seven_day:fable")

      assert %{used_percent: nil, state: :reset} =
               window("claude-code", "seven_day:fable", ~U[2026-12-14 02:00:01Z])
    end

    # Review 2: after a weekly hit with no reset, a 3% figure whose week
    # began after the hit was thrown away.
    test "with no reset known, gives way to a figure from a period that began after it", %{
      session: session
    } do
      hit(session, "You've hit your weekly limit", @now)

      assert %{state: :uncertain, used_percent: 100.0, resets_by: by} =
               window("claude-code", "seven_day", DateTime.add(@now, 1, :hour))

      assert DateTime.compare(by, DateTime.add(@now, 7, :day)) == :eq

      Usage.record(
        "claude-code",
        "status_line",
        answer(~U[2026-12-12 09:00:00Z], [
          reading(used_percent: 3.0, resets_at: ~U[2026-12-19 08:30:00Z])
        ])
      )

      assert %{state: :current, used_percent: 3.0, source: "status_line"} =
               window("claude-code", "seven_day", ~U[2026-12-12 09:00:01Z])
    end

    test "with no reset known, a figure from its own period after it does not lower it", %{
      session: session
    } do
      hit(session, "You've hit your weekly limit", @now)

      Usage.record(
        "claude-code",
        "status_line",
        answer(DateTime.add(@now, 60), [reading(used_percent: 40.0)])
      )

      assert %{state: :current, used_percent: 100.0, resets_at: ~U[2026-12-14 02:00:00Z]} =
               window("claude-code", "seven_day", DateTime.add(@now, 120))
    end

    test "with no reset known anywhere, lasts the window's length at most", %{session: session} do
      hit(session, "You've hit your session limit", @now)

      assert %{state: :uncertain, used_percent: 100.0} =
               window("claude-code", "five_hour", DateTime.add(@now, 4, :hour))

      assert window("claude-code", "five_hour", DateTime.add(@now, 5, :hour)) == nil
    end

    test "a hit on another account than the current one does not count", %{session: session} do
      Usage.record(
        "claude-code",
        "usage_cache",
        answer(~U[2026-12-11 07:00:00Z], [reading()], account: "a")
      )

      hit(session, "You've hit your weekly limit · resets Dec 13, 9pm (UTC)", @now)
      assert %{used_percent: 100.0} = window("claude-code", "seven_day")

      Usage.record(
        "claude-code",
        "usage_cache",
        answer(DateTime.add(@now, 60), [reading(used_percent: 5.0)], account: "b")
      )

      assert %{used_percent: 5.0} = window("claude-code", "seven_day", DateTime.add(@now, 120))
    end

    test "is kept as a hit, with the task and its model", %{session: session} do
      Usage.subscribe()
      failure = %{error: "rate_limit", message: "API Error: Rate limit reached"}

      assert {:limit, usage} = Usage.note_failure(session, failure)
      assert_receive :usage_changed

      assert %{harness: "claude-code", windows: [], recent_limit_hits: [hit]} = usage
      assert %{model: "fable", task: "worker", message: "API Error: Rate limit reached"} = hit
      assert %{limit: nil, resets_at: nil, window: nil} = hit
      assert hit.task_id == session.id

      assert [%{hits: [%Hit{error: "rate_limit", session_name: "worker"}]}] = Usage.snapshot()
    end

    test "the report has the window as it now stands", %{session: session} do
      message = "You've hit your Fable limit · resets Dec 13, 9pm (America/New_York)"

      assert {:limit, usage} = hit(session, message, @now)

      assert [%{limit: "Fable", window: "seven_day:fable", resets_at: "2026-12-14T02:00:00Z"}] =
               usage.recent_limit_hits

      assert [
               %{
                 window: "seven_day:fable",
                 model: "fable",
                 state: "current",
                 used_percent: 100.0,
                 resets_at: "2026-12-14T02:00:00Z",
                 source: "limit_message"
               }
             ] = usage.windows

      assert %{reached: true, limit: "Fable", resets_at: "2026-12-14T02:00:00Z"} = usage.hit
    end

    test "a limit the message gives no window for is kept as a hit alone", %{session: session} do
      assert {:limit, usage} = hit(session, "You've hit your monthly spend limit", @now)
      assert %{windows: [], recent_limit_hits: [%{limit: "monthly spend"}]} = usage
    end

    test "says when the harness did not say the limit was reached", %{session: session} do
      assert {:limit, %{hit: %{reached: false, limit: nil, resets_at: nil}}} =
               Usage.note_failure(session, %{error: "rate_limit", message: "API Error: 429"})
    end

    test "Codex's usage limit is reached even with no window or reset to show" do
      session = create_session(%{name: "codex-task", harness: "codex"})
      message = "You've hit your usage limit. Upgrade to Pro or try again at 3:04 PM."

      assert {:limit, %{windows: [], hit: %{reached: true, limit: "usage", resets_at: nil}}} =
               Usage.note_failure(session, %{error: nil, message: message})

      assert {:limit, %{hit: %{reached: true}}} =
               Usage.note_failure(session, %{error: "usage_limit_exceeded", message: ""})

      assert {:limit, %{hit: %{reached: false}}} =
               Usage.note_failure(session, %{error: "rate_limit_exceeded", message: "slow down"})
    end

    test "nothing is kept while usage tracking is off", %{session: session} do
      usage = Application.get_env(:joseph, :usage)
      Application.put_env(:joseph, :usage, Keyword.put(usage || [], :enabled, false))
      on_exit(fn -> Application.put_env(:joseph, :usage, usage) end)

      message = "You've hit your Fable limit · resets Dec 13, 9pm (America/New_York)"
      assert hit(session, message, @now) == :ok
      assert Repo.all(Hit) == []
      assert Usage.snapshot(@now) |> hd() |> Map.fetch!(:windows) == []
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

      assert %{hits: [%Hit{session_name: "recent"}]} = harness("codex")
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

  describe "two callers at once" do
    alias Ecto.Adapters.SQL.Sandbox

    setup do
      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.delete_all(Window)
          Repo.delete_all(Source)
        end)
      end)
    end

    # Outside the test's sandbox, so that each process has a connection
    # of its own, as the collector, the page and the tool do.
    test "take turns instead of failing on SQLite's one writer" do
      parent = self()

      holder =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            Repo.transaction(fn ->
              Repo.insert!(%Source{harness: "codex", source: "rollout"})
              send(parent, :writing)
              Process.sleep(300)
            end)
          end)
        end)

      assert_receive :writing, 5_000

      recorded =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            Usage.record("codex", "app_server", answer(~U[2026-12-11 07:00:00Z], [reading()]))
          end)
        end)

      Task.await(holder)
      assert Task.await(recorded) == true

      sources =
        Sandbox.unboxed_run(Repo, fn -> Enum.map(Usage.source_states("codex"), & &1.source) end)

      assert Enum.sort(sources) == ["app_server", "rollout"]
    end
  end

  describe "safely/2" do
    test "logs the kind of error and never its message" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Usage.safely("reading a source", fn ->
                   raise ArgumentError, "secret-value-from-the-file"
                 end) == {:error, ArgumentError}

          assert Usage.safely("reading a source", fn -> exit(:secret_reason) end) ==
                   {:error, :exit}
        end)

      assert log =~ "reading a source failed (ArgumentError)"
      assert log =~ "reading a source failed (exit)"
      refute log =~ "secret"
    end
  end

  defp agent(name), do: Enum.find(Usage.for_agent(@now).harnesses, &(&1.harness == name))

  defp agent_window(name, key), do: Enum.find(agent(name).windows, &(&1.window == key))

  describe "for_agent/1" do
    test "gives the windows in plain terms, with what each source is" do
      Usage.record(
        "claude-code",
        "usage_cache",
        answer(
          ~U[2026-12-11 04:56:00Z],
          [
            reading(
              key: "seven_day:fable",
              label: "Weekly · Fable",
              model: "fable",
              used_percent: 98.1
            )
          ],
          plan: "Ultra"
        )
      )

      Usage.record("claude-code", "status_line", answer(~U[2026-12-11 07:00:00Z], [reading()]))

      assert %{now: "2026-12-11T08:00:00Z", harnesses: [claude], sources: sources} =
               Usage.for_agent(@now)

      assert %{
               harness: "claude-code",
               plan: "Ultra",
               ordinary_usage_allowed: nil,
               account_changed_at: nil,
               source_errors: [],
               windows: [weekly, fable]
             } = claude

      assert weekly == %{
               window: "seven_day",
               label: "Weekly",
               model: nil,
               state: "current",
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
      Usage.record(
        "codex",
        "rollout",
        answer(~U[2026-12-11 07:00:00Z], [reading(resets_at: ~U[2026-12-11 07:30:00Z])])
      )

      assert %{state: "reset", used_percent: nil, left_percent: nil, note: note} =
               agent_window("codex", "seven_day")

      assert note =~ "reset at 2026-12-11T07:30:00Z"
      assert note =~ "65% used then, 60 minutes ago"
      assert note =~ "other things on the account may have used"
    end

    test "names the sources that could not be read" do
      Usage.record_failure("codex", "app_server", {:exited, 3}, @now)

      assert %{source_errors: [%{source: "app_server", error: "exited 3", since: since}]} =
               agent("codex")

      assert since == "2026-12-11T08:00:00Z"
    end
  end

  describe "collect/1 and refresh/0" do
    @describetag :capture_log

    setup do
      root = Path.join(System.tmp_dir!(), "joseph-usage-#{System.unique_integer([:positive])}")
      runtime = Path.join(root, "runtime")
      File.mkdir_p!(Path.join(runtime, "a-session"))

      # The fixtures with their times moved to now: the cache fetched an
      # hour ago, and every window still running.
      now = DateTime.utc_now()
      later = now |> DateTime.add(3, :day) |> DateTime.to_iso8601()

      status =
        fixture_json("status_line.json")
        |> put_in(["rate_limits", "five_hour", "resets_at"], DateTime.to_unix(now) + 7_200)
        |> put_in(["rate_limits", "seven_day", "resets_at"], DateTime.to_unix(now) + 259_200)

      File.write!(
        Path.join([runtime, "a-session", ClaudeCode.status_file()]),
        Jason.encode!(status)
      )

      state =
        fixture_json("claude.json")
        |> update_in(["cachedUsageUtilization"], fn cached ->
          cached
          |> Map.put("fetchedAtMs", DateTime.to_unix(now, :millisecond) - 3_600_000)
          |> put_in(["utilization", "seven_day", "resets_at"], later)
          |> update_in(["utilization", "limits"], fn limits ->
            Enum.map(limits, &Map.put(&1, "resets_at", later))
          end)
        end)

      File.write!(Path.join(root, ".claude.json"), Jason.encode!(state))

      sessions = Path.join(root, "codex/sessions/2026/12/11")
      File.mkdir_p!(sessions)
      File.cp!(Path.join(@fixtures, "rollout.jsonl"), Path.join(sessions, "rollout-2026-x.jsonl"))

      harnesses = Application.get_env(:joseph, :harnesses)
      paths = Application.get_env(:joseph, :paths)
      usage = Application.get_env(:joseph, :usage)
      claude = Application.get_env(:joseph, Joseph.Harness.ClaudeCode)
      codex = Application.get_env(:joseph, Joseph.Harness.Codex)

      Application.put_env(:joseph, :paths, Keyword.put(paths, :runtime, runtime))
      # The status line is read whether or not jq is installed here.
      Application.put_env(:joseph, :usage, Keyword.put(usage || [], :jq, "/bin/true"))

      Application.put_env(
        :joseph,
        Joseph.Harness.ClaudeCode,
        Keyword.put(claude || [], :config_file, Path.join(root, ".claude.json"))
      )

      Application.put_env(
        :joseph,
        Joseph.Harness.Codex,
        (codex || [])
        |> Keyword.put(:home, Path.join(root, "codex"))
        |> Keyword.put(:command, "/nowhere/codex")
      )

      on_exit(fn ->
        Application.put_env(:joseph, :harnesses, harnesses)
        Application.put_env(:joseph, :paths, paths)
        Application.put_env(:joseph, :usage, usage)

        for {key, value} <- [{Joseph.Harness.ClaudeCode, claude}, {Joseph.Harness.Codex, codex}] do
          if value,
            do: Application.put_env(:joseph, key, value),
            else: Application.delete_env(:joseph, key)
        end

        File.rm_rf!(root)
      end)

      %{root: root}
    end

    defp real_harnesses do
      Application.put_env(:joseph, :harnesses, %{
        "claude-code" => Joseph.Harness.ClaudeCode,
        "codex" => Joseph.Harness.Codex
      })
    end

    test "reads nothing while the harnesses are stand-ins" do
      assert Usage.collect() == []
      assert Usage.windows() == []
    end

    test "reads the sources of each real harness and keeps each answer" do
      real_harnesses()

      assert [
               {"claude-code", "status_line", :changed},
               {"claude-code", "usage_cache", :changed},
               {"codex", "rollout", :changed}
             ] = Enum.sort(Usage.collect(app_server: false))

      now = DateTime.utc_now()
      claude = harness("claude-code", now)
      windows = Map.new(claude.windows, &{&1.key, &1})

      # The status line file was written just now, which is after the cache
      # was fetched, so its weekly figure is the one shown.
      assert %{used_percent: 65.0, source: "status_line"} = windows["seven_day"]
      assert %{used_percent: 23.5, source: "status_line"} = windows["five_hour"]

      assert %{used_percent: 98.1, source: "usage_cache", model: "fable"} =
               windows["seven_day:fable"]

      assert claude.plan == "Ultra"

      assert %{plan: "plus"} = harness("codex", now)

      assert [
               {"codex", "rollout", "five_hour", 3.0},
               {"codex", "rollout", "seven_day", 1.0}
             ] =
               for(
                 w <- Usage.windows("codex"),
                 do: {w.harness, w.source, w.key, w.used_percent}
               )

      # Nothing has changed, so a second reading writes nothing.
      assert Enum.all?(Usage.collect(app_server: false), fn {_, _, outcome} ->
               outcome == :unchanged
             end)
    end

    # Review 2: a refresh that lost every source returned the stored
    # snapshot as if it had worked.
    test "a refresh says which sources it could not read, and keeps each error", %{root: root} do
      real_harnesses()
      File.write!(Path.join(root, ".claude.json"), ~s({"cachedUsageUtilization": {"a" 1}}))

      assert [
               %{harness: "claude-code", source: "usage_cache", error: "not_json"},
               %{harness: "codex", source: "app_server", error: "codex_not_found"}
             ] = Enum.sort_by(Usage.refresh(), &{&1.harness, &1.source})

      assert %{errors: [%{source: "usage_cache", error: "not_json"}]} =
               harness("claude-code", DateTime.utc_now())
    end

    test "without jq the status line is not read, and says why" do
      real_harnesses()

      Application.put_env(
        :joseph,
        :usage,
        Keyword.put(Application.get_env(:joseph, :usage), :jq, nil)
      )

      assert {"claude-code", "status_line", {:error, :jq_not_found}} in Usage.collect(
               app_server: false
             )

      assert %{errors: [%{source: "status_line", error: "jq_not_found"}]} =
               harness("claude-code", DateTime.utc_now())
    end

    test "a source that has nothing to say is no error" do
      real_harnesses()
      File.rm!(Path.join(root_of(), ".claude.json"))

      assert {"claude-code", "usage_cache", :none} in Usage.collect(app_server: false)
    end
  end

  defp fixture_json(name), do: @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!()

  defp root_of do
    :joseph
    |> Application.get_env(Joseph.Harness.ClaudeCode)
    |> Keyword.fetch!(:config_file)
    |> Path.dirname()
  end
end
