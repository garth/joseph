defmodule Joseph.Usage.CollectorTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Tools
  alias Joseph.Usage
  alias Joseph.Usage.{ClaudeApi, Collector}

  @moduletag :tmp_dir
  @fixture "test/support/fixtures/usage/rate_limits.json"
  @minute 60

  setup %{tmp_dir: dir} do
    test = self()
    credentials = Path.join(dir, ".credentials.json")
    File.write!(credentials, Jason.encode!(%{"claudeAiOauth" => %{"accessToken" => "t"}}))

    Req.Test.stub(ClaudeApi, fn conn ->
      send(test, :claude_asked)
      Plug.Conn.send_resp(conn, 200, "{}")
    end)

    answer = @fixture |> File.read!() |> Jason.decode!()
    codex = spawn_link(fn -> fake_app_server(test, answer) end)
    runtime = Path.join(dir, "runtime")
    File.mkdir_p!(runtime)

    %{
      opts: [
        name: :"collector_#{System.unique_integer([:positive])}",
        interval: nil,
        runtime: runtime,
        claude_api: [credentials: credentials],
        app_server: codex
      ],
      runtime: runtime
    }
  end

  # Answers account/rateLimits/read as Codex's app server would, and says
  # so to the test.
  defp fake_app_server(test, answer) do
    receive do
      {:"$gen_call", from, :read} ->
        send(test, :codex_asked)
        GenServer.reply(from, {:ok, answer})
        fake_app_server(test, answer)
    end
  end

  defp start(opts) do
    pid = start_supervised!({Collector, opts}, id: opts[:name] || Collector)
    Req.Test.allow(ClaudeApi, self(), pid)
    pid
  end

  defp later(minutes), do: DateTime.add(DateTime.utc_now(), minutes * @minute)

  # Waits until no request is out, so that the next tick can ask again.
  defp settled(name, tries \\ 100) do
    cond do
      :sys.get_state(name).tasks == %{} -> :ok
      tries == 0 -> flunk("a request never finished")
      true -> Process.sleep(10) && settled(name, tries - 1)
    end
  end

  defp tick(name, now) do
    started = Collector.tick(name, now)
    settled(name)
    started
  end

  defp quiet do
    refute_received :claude_asked
    refute_received :codex_asked
  end

  test "asks nothing, and reads no status line, while nothing is active",
       %{opts: opts, runtime: runtime} do
    session = Path.join(runtime, "s1")
    File.mkdir_p!(session)

    File.write!(
      Path.join(session, "status-line.json"),
      ~s({"rate_limits":{"five_hour":{"used_percentage":20,"resets_at":1797030000}}})
    )

    start(opts)

    for minutes <- [0, 31, 120, 24 * 60], do: assert(tick(opts[:name], later(minutes)) == [])

    quiet()
    assert Usage.current() == []
  end

  test "a session that worked lately is the reason to ask, every 30 minutes",
       %{opts: opts, runtime: runtime} do
    running_session(%{harness: "claude-code"})
    running_session(%{harness: "codex"})
    File.mkdir_p!(Path.join(runtime, "s1"))

    File.write!(
      Path.join([runtime, "s1", "status-line.json"]),
      ~s({"rate_limits":{"five_hour":{"used_percentage":20,"resets_at":1797030000}}})
    )

    start(opts)
    name = opts[:name]

    assert tick(name, later(0)) == ["usage_api", "app_server"]
    assert_received :claude_asked
    assert_received :codex_asked

    assert [%{harness: "claude-code", active: true}, %{harness: "codex", active: true}] =
             Usage.current()

    assert tick(name, later(20)) == []
    quiet()

    assert tick(name, later(31)) == ["usage_api", "app_server"]
    assert_received :claude_asked
    assert_received :codex_asked
  end

  test "a harness whose last session stopped long ago is not asked", %{opts: opts} do
    session = running_session(%{harness: "codex"})
    {:ok, _} = Joseph.Sessions.set_status(session.id, "idle")
    start(opts)

    assert tick(opts[:name], later(0)) == ["app_server"]
    assert_received :codex_asked

    # 46 minutes on, the idle session no longer counts.
    assert tick(opts[:name], later(46)) == []
    assert tick(opts[:name], later(90)) == []
    quiet()
  end

  test "the floor holds against repeated requests", %{opts: opts} do
    start(opts)
    server = opts[:name]

    # Asked for, the sources are read even with nothing active.
    assert Usage.refresh(:all, server: server, wait: true) == :ok
    assert_received :claude_asked
    assert_received :codex_asked

    for _ <- 1..5 do
      Usage.refresh(:all, server: server)
      assert Usage.refresh(:all, server: server, wait: true) == :ok
    end

    # Nor does a tick while the floor holds, active or not.
    running_session(%{harness: "codex"})
    assert tick(server, later(9)) == []
    quiet()

    # Eleven minutes on, Codex's floor of ten has passed and Anthropic's
    # of fifteen has not: a request asks Codex alone.
    Usage.put_polled("codex", "app_server", later(-11), later(-1))
    Usage.put_polled("claude-code", "usage_api", later(-11), later(4))
    assert Usage.refresh(:all, server: server, wait: true) == :ok
    assert_received :codex_asked
    refute_received :claude_asked
  end

  test "get_usage asks for fresh figures and waits for them", %{opts: opts} do
    start(Keyword.delete(opts, :name))
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})

    assert {:ok, %{rows: rows, harnesses: harnesses}} = Tools.call(coordinator, "get_usage", %{})
    assert_received :claude_asked
    assert_received :codex_asked
    assert [%{harness: "codex", idle: true}, %{harness: "codex", idle: true}] = rows
    assert Enum.find(harnesses, &(&1.harness == "codex")).active == false

    assert {:ok, _} = Tools.call(coordinator, "get_usage", %{})
    quiet()
  end

  test "a restart asks no sooner than the collector would have", %{opts: opts} do
    running_session(%{harness: "claude-code"})
    running_session(%{harness: "codex"})
    start(opts)
    assert tick(opts[:name], later(0)) == ["usage_api", "app_server"]
    assert_received :claude_asked
    assert_received :codex_asked

    stop_supervised!(opts[:name])
    start(opts)

    assert tick(opts[:name], later(1)) == []
    assert tick(opts[:name], later(16)) == []
    quiet()
    assert tick(opts[:name], later(31)) == ["usage_api", "app_server"]
  end

  test "a long Retry-After holds Anthropic off, across a restart", %{opts: opts} do
    Req.Test.stub(ClaudeApi, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("retry-after", "3600")
      |> Plug.Conn.send_resp(429, "{}")
    end)

    running_session(%{harness: "claude-code"})
    start(opts)
    assert tick(opts[:name], later(0)) == ["usage_api"]

    assert_in_delta DateTime.diff(Usage.not_before("claude-code", "usage_api"), later(0)),
                    3600,
                    5

    stop_supervised!(opts[:name])
    start(opts)
    assert tick(opts[:name], later(31)) == []
    assert tick(opts[:name], later(61)) == ["usage_api"]
  end

  test "a turn that failed on a limit asks again, within the floor", %{opts: opts} do
    start(opts)
    server = opts[:name]

    refute Usage.turn_failed("codex", "server_error", server: server)
    refute Usage.turn_failed("fake", "rate_limit", server: server)
    assert Usage.turn_failed("codex", "usage_limit_exceeded", server: server, wait: true)
    assert_received :codex_asked
    refute_received :claude_asked

    assert Usage.turn_failed("claude-code", "rate_limit", server: server, wait: true)
    assert_received :claude_asked

    assert Usage.turn_failed("codex", "usage_limit_exceeded", server: server, wait: true)
    quiet()
  end

  test "Copilot's headless server is asked while a copilot session works",
       %{opts: opts, tmp_dir: dir} do
    command = Path.join(dir, "copilot")

    File.write!(command, """
    #!/bin/sh
    echo asked >> "$OUT/asked"
    cat "$ANSWERS"
    exec cat > /dev/null
    """)

    File.chmod!(command, 0o755)
    reset = DateTime.utc_now() |> DateTime.add(20 * 86_400) |> DateTime.to_iso8601()

    quota = %{
      "quotaSnapshots" => %{
        "premium_interactions" => %{
          "isUnlimitedEntitlement" => false,
          "entitlementRequests" => 1500,
          "usedRequests" => 150,
          "usageAllowedWithExhaustedQuota" => false,
          "overage" => 0,
          "overageAllowedWithExhaustedQuota" => false,
          "remainingPercentage" => 90,
          "resetDate" => reset
        }
      }
    }

    auth = %{"authInfo" => %{"login" => "someone", "copilotUser" => %{"copilot_plan" => "pro"}}}
    answers = Path.join(dir, "answers")

    File.write!(
      answers,
      Enum.map(
        [%{jsonrpc: "2.0", id: 1, result: quota}, %{jsonrpc: "2.0", id: 2, result: auth}],
        &Joseph.Harness.Copilot.Headless.frame/1
      )
    )

    copilot = [command: command, cd: dir, env: [{"ANSWERS", answers}, {"OUT", dir}]]
    opts = opts |> Keyword.put(:copilot, copilot) |> Keyword.put(:app_server, nil)
    start(opts)

    assert tick(opts[:name], later(0)) == []
    refute File.exists?(Path.join(dir, "asked"))

    running_session(%{harness: "copilot"})
    assert tick(opts[:name], later(0)) == ["quota_api"]
    assert File.read!(Path.join(dir, "asked")) == "asked\n"

    assert [%{harness: "copilot", plan: "Pro", windows: [%{window: "monthly", percent: 10.0}]}] =
             Enum.filter(Usage.current(), &(&1.harness == "copilot"))

    # Within the floor nothing is asked, however often it is wanted.
    assert tick(opts[:name], later(5)) == []
    assert Usage.turn_failed("copilot", "rate_limit", server: opts[:name], wait: true)
    assert File.read!(Path.join(dir, "asked")) == "asked\n"
    assert tick(opts[:name], later(31)) == ["quota_api"]
  end
end
