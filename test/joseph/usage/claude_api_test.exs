defmodule Joseph.Usage.ClaudeApiTest do
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest, only: [render_component: 2]
  import Joseph.SessionHelpers

  alias Joseph.MCP.Tools
  alias Joseph.Repo
  alias Joseph.Usage
  alias Joseph.Usage.{ClaudeApi, Collector}

  @token "sk-ant-oat01-NEVER-SHOW-THIS-TOKEN-4242"
  @fixture "test/support/fixtures/usage/oauth_usage.json"
  @hour 3_600_000

  setup %{tmp_dir: dir} do
    path = Path.join(dir, ".credentials.json")
    now = System.system_time(:millisecond)
    write_login(path, %{"expiresAt" => now + @hour})
    %{credentials: path, now: now}
  end

  @moduletag :tmp_dir

  defp write_login(path, changes) do
    oauth =
      Map.merge(
        %{
          "accessToken" => @token,
          "refreshToken" => "sk-ant-ort01-ALSO-SECRET",
          "expiresAt" => nil,
          "refreshTokenExpiresAt" => nil,
          "subscriptionType" => "max",
          "rateLimitTier" => "default_claude_max_20x",
          "accountUuid" => "acct-1"
        },
        changes
      )

    File.write!(path, Jason.encode!(%{"claudeAiOauth" => oauth, "mcpOAuth" => %{"x" => %{}}}))
  end

  defp answer(status \\ 200, body \\ File.read!(@fixture), headers \\ []) do
    test = self()

    Req.Test.stub(ClaudeApi, fn conn ->
      send(test, {:asked, conn})
      conn = Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_resp_header(c, k, v) end)
      Plug.Conn.send_resp(conn, status, body)
    end)
  end

  test "the sign-in is read from the folder the server keeps it in, when it has one",
       %{tmp_dir: dir} do
    refute ClaudeApi.credentials_file() == Path.join(dir, ".credentials.json")

    Application.put_env(:joseph, :claude_login_dir, dir)
    on_exit(fn -> Application.delete_env(:joseph, :claude_login_dir) end)

    assert ClaudeApi.credentials_file() == Path.join(dir, ".credentials.json")
    answer()
    assert {:ok, _reading} = ClaudeApi.fetch()

    # Sandboxed tasks write to that folder, so a link there is not followed.
    elsewhere = Path.join(dir, "elsewhere.json")
    File.rename!(Path.join(dir, ".credentials.json"), elsewhere)
    File.ln_s!(elsewhere, Path.join(dir, ".credentials.json"))
    assert ClaudeApi.fetch() == {:error, :unreadable}
  end

  describe "in the folder the server keeps the sign-in in, which sandboxed tasks write to," do
    setup %{tmp_dir: dir, credentials: path} do
      Application.put_env(:joseph, :claude_login_dir, dir)
      on_exit(fn -> Application.delete_env(:joseph, :claude_login_dir) end)
      Req.Test.stub(ClaudeApi, fn _conn -> flunk("asked with a file that is not the sign-in") end)

      # What is the user's, and not for a task to hand to the server.
      elsewhere = Path.join(dir, "elsewhere.json")
      File.cp!(path, elsewhere)
      %{elsewhere: elsewhere}
    end

    test "a link put in the file's place after the look is not read",
         %{credentials: path, elsewhere: elsewhere} do
      Process.put({Joseph.Harness.ClaudeCode.Login, :before_open}, fn path ->
        File.rm!(path)
        File.ln_s!(elsewhere, path)
      end)

      assert ClaudeApi.fetch() == {:error, :unreadable}
      assert File.read_link!(path) == elsewhere
    end

    test "a file that was asked for by name is the one that is read", %{credentials: path} do
      other = Path.join(Path.dirname(path), "other.json")
      File.write!(other, "{")
      answer()
      assert ClaudeApi.fetch(credentials: other) == {:error, :not_json}
      assert {:ok, _reading} = ClaudeApi.fetch(credentials: path)
    end

    test "a FIFO put in the file's place after the look is not waited for",
         %{credentials: path} do
      Process.put({Joseph.Harness.ClaudeCode.Login, :before_open}, fn path ->
        File.rm!(path)
        {_, 0} = System.cmd("mkfifo", [path])
      end)

      assert ClaudeApi.fetch() == {:error, :unreadable}
      assert File.lstat!(path).type == :other
    end

    test "a file with another name, or one others can write, is not read",
         %{credentials: path, elsewhere: elsewhere} do
      File.rm!(path)
      File.ln!(elsewhere, path)
      assert ClaudeApi.fetch() == {:error, :unreadable}

      File.rm!(path)
      File.cp!(elsewhere, path)
      File.chmod!(path, 0o666)
      assert ClaudeApi.fetch() == {:error, :unreadable}

      File.chmod!(path, 0o644)
      answer()
      assert {:ok, _reading} = ClaudeApi.fetch()
    end

    test "a FIFO, a folder or no file is as it is anywhere else", %{credentials: path} do
      File.rm!(path)
      assert ClaudeApi.fetch() == {:error, :not_signed_in}

      {_, 0} = System.cmd("mkfifo", [path])
      task = Task.async(fn -> ClaudeApi.fetch() end)
      assert Task.await(task, 2_000) == {:error, :unreadable}

      File.rm!(path)
      File.mkdir_p!(path)
      assert ClaudeApi.fetch() == {:error, :unreadable}

      File.rmdir!(path)
      File.write!(path, String.duplicate(" ", 1_048_577))
      assert ClaudeApi.fetch() == {:error, :unreadable}

      File.write!(path, "{}")
      assert ClaudeApi.fetch() == {:error, :not_signed_in}

      File.write!(path, "{\"claudeAiOauth\": ")
      assert ClaudeApi.fetch() == {:error, :not_json}
    end

    test "the file's time is the time of the file that was read", %{credentials: path} do
      File.touch!(path, 1_800_000_000)
      answer()
      assert {:ok, reading} = ClaudeApi.fetch()
      assert reading.account_since == ~U[2027-01-15 08:00:00Z]
    end
  end

  test "reads each model's limit with the account and plan", %{credentials: path} do
    answer()
    assert {:ok, reading} = ClaudeApi.fetch(credentials: path)

    assert_received {:asked, conn}
    assert conn.host == "api.anthropic.com"
    assert conn.request_path == "/api/oauth/usage"
    assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer " <> @token]
    assert Plug.Conn.get_req_header(conn, "anthropic-beta") == ["oauth-2025-04-20"]

    assert %{source: "usage_api", account: "acct-1", plan: "Max 20x"} = reading

    # The plan's own windows are the status line's, and a surface is no
    # model: only Fable and Opus are taken.
    assert [
             %{
               window: "model:fable:10080",
               label: "Fable weekly",
               percent: 100.0,
               minutes: 10_080,
               resets_at: fable
             },
             %{window: "model:opus:10080", label: "Opus weekly", percent: 41.0}
           ] = reading.windows

    assert fable == ~U[2026-12-14 02:00:00Z]
  end

  test "fails closed on a malformed answer", %{credentials: path} do
    good = @fixture |> File.read!() |> Jason.decode!()

    bad = [
      "{not json",
      "[]",
      Jason.encode!(Map.put(good, "limits", %{})),
      Jason.encode!(
        update_in(good, ["limits"], fn [a, b | rest] ->
          [a, b |> Map.put("percent_precise", "a lot") |> Map.delete("percent") | rest]
        end)
      ),
      Jason.encode!(
        update_in(good, ["limits"], fn [a, b | rest] ->
          [a, put_in(b, ["scope", "model"], "Fable") | rest]
        end)
      ),
      Jason.encode!(
        update_in(good, ["limits"], fn [a, b | rest] ->
          [a, Map.put(b, "resets_at", "soon") | rest]
        end)
      ),
      Jason.encode!(update_in(good, ["limits"], &(&1 ++ [Enum.at(&1, 1)])))
    ]

    for body <- bad do
      answer(200, body)
      assert {:error, kind} = ClaudeApi.fetch(credentials: path)
      assert kind in [:not_json, :unexpected_shape], body
    end
  end

  test "answers 401, 429, other statuses and timeouts with a kind alone", %{credentials: path} do
    answer(401, "{}")
    assert ClaudeApi.fetch(credentials: path) == {:error, :sign_in_refused}

    answer(429, "{}", [{"retry-after", "1800"}])
    assert ClaudeApi.fetch(credentials: path) == {:error, {:rate_limited, 1800}}

    answer(429, "{}")
    assert ClaudeApi.fetch(credentials: path) == {:error, {:rate_limited, 0}}

    answer(503, "{}")
    assert ClaudeApi.fetch(credentials: path) == {:error, {:status, 503}}

    Req.Test.stub(ClaudeApi, &Req.Test.transport_error(&1, :timeout))
    assert ClaudeApi.fetch(credentials: path) == {:error, :timeout}

    Req.Test.stub(ClaudeApi, &Req.Test.transport_error(&1, :econnrefused))
    assert ClaudeApi.fetch(credentials: path) == {:error, :unreachable}
  end

  test "never asks with a lapsed token, and never refreshes it", %{credentials: path, now: now} do
    Req.Test.stub(ClaudeApi, fn _conn -> flunk("asked with a lapsed token") end)

    write_login(path, %{"expiresAt" => now - 1, "refreshTokenExpiresAt" => now + @hour})
    before = File.read!(path)
    assert ClaudeApi.fetch(credentials: path) == {:error, :token_expired}
    assert File.read!(path) == before

    write_login(path, %{"expiresAt" => now - 1, "refreshTokenExpiresAt" => now - 1})
    assert ClaudeApi.fetch(credentials: path) == {:error, :sign_in_expired}

    write_login(path, %{"accessToken" => nil})
    assert ClaudeApi.fetch(credentials: path) == {:error, :not_signed_in}

    write_login(path, %{"expiresAt" => "tomorrow"})
    assert ClaudeApi.fetch(credentials: path) == {:error, :unexpected_shape}

    File.write!(path, "{\"claudeAiOauth\": ")
    assert ClaudeApi.fetch(credentials: path) == {:error, :not_json}

    # A name twice, whichever of the two would do, is no sign-in to read.
    write_login(path, %{"expiresAt" => now + @hour})
    good = File.read!(path)

    for text <- [
          String.replace(good, ~s("accessToken":), ~s("accessToken":null,"accessToken":)),
          String.replace(good, ~s({"claudeAiOauth":), ~s({"claudeAiOauth":null,"claudeAiOauth":))
        ] do
      refute text == good
      File.write!(path, text)
      assert ClaudeApi.fetch(credentials: path) == {:error, :not_json}
    end

    File.rm!(path)
    assert ClaudeApi.fetch(credentials: path) == {:error, :not_signed_in}
  end

  test "a FIFO or a folder in place of the credentials is refused unread",
       %{credentials: path, tmp_dir: dir} do
    Req.Test.stub(ClaudeApi, fn _conn -> flunk("asked without a regular file") end)

    File.rm!(path)
    {_, 0} = System.cmd("mkfifo", [path])
    # A read of a FIFO with no writer would wait for ever.
    task = Task.async(fn -> ClaudeApi.fetch(credentials: path) end)
    assert Task.await(task, 2_000) == {:error, :unreadable}

    File.rm!(path)
    File.mkdir_p!(path)
    assert ClaudeApi.fetch(credentials: path) == {:error, :unreadable}

    # A link to a regular file is followed.
    File.rmdir!(path)
    real = Path.join(dir, "real.json")
    write_login(real, %{"expiresAt" => System.system_time(:millisecond) + @hour})
    File.ln_s!(real, path)
    answer()
    assert {:ok, _reading} = ClaudeApi.fetch(credentials: path)
  end

  test "no sign-in is a quiet note, not an expired one", %{credentials: path} do
    File.rm!(path)
    Collector.collect_claude_api(credentials: path)

    assert [%{annotations: [%{kind: :not_signed_in, message: "Not signed in with Claude" <> _}]}] =
             Usage.current()
  end

  test "a model's limits are keyed by their length, and unknown lengths are passed over",
       %{credentials: path} do
    long = String.duplicate("Fable ", 20)

    limits = [
      %{
        "kind" => "session_scoped",
        "group" => "session",
        "percent" => 12,
        "resets_at" => "2026-12-11T16:00:00+00:00",
        "scope" => %{"model" => %{"display_name" => "Fable"}}
      },
      %{
        "kind" => "weekly_scoped",
        "group" => "weekly",
        "percent" => 70,
        "resets_at" => "2026-12-14T02:00:00+00:00",
        "scope" => %{"model" => %{"display_name" => "Fable"}}
      },
      %{
        "kind" => "monthly_scoped",
        "group" => "monthly",
        "percent" => 3,
        "resets_at" => "2026-12-31T00:00:00+00:00",
        "scope" => %{"model" => %{"display_name" => "Fable"}}
      },
      %{
        "kind" => "weekly_scoped",
        "group" => "weekly",
        "percent" => 5,
        "resets_at" => nil,
        "scope" => %{"model" => %{"display_name" => long}}
      }
    ]

    answer(200, Jason.encode!(%{"limits" => limits}))
    assert {:ok, %{windows: [session, weekly, other]}} = ClaudeApi.fetch(credentials: path)

    assert %{window: "model:fable:300", label: "Fable 5-hour", percent: 12.0} = session
    assert %{window: "model:fable:10080", label: "Fable weekly", percent: 70.0} = weekly
    assert String.length(other.label) <= 40 + String.length(" weekly")
    assert String.length(other.model) <= 40
  end

  test "a failure keeps the last figures, marked stale, and says why", %{credentials: path} do
    answer(200, resetting_tomorrow())
    Collector.collect_claude_api(credentials: path)

    answer(429, "{}")
    assert {:error, {:rate_limited, 0}} = Collector.collect_claude_api(credentials: path)

    [claude] = Usage.current()
    assert [%{window: "model:fable:10080", percent: 100.0, stale: true}, _opus] = claude.windows

    assert [%{kind: :error, message: "Anthropic is turning usage checks away" <> _}] =
             claude.annotations

    answer(401, "{}")
    Collector.collect_claude_api(credentials: path)
    assert [%{annotations: [%{kind: :signed_out}], windows: [_, _]}] = Usage.current()

    answer(200, resetting_tomorrow())
    Collector.collect_claude_api(credentials: path)
    assert [%{annotations: [], windows: [%{stale: false}, _]}] = Usage.current()
  end

  # The fixture with every window resetting a day from now. The fixture's
  # own reset times are fixed, and once one has passed its window reads
  # as reset, not with the figure it was given.
  defp resetting_tomorrow do
    later = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()

    @fixture
    |> File.read!()
    |> Jason.decode!()
    |> update_in(["limits"], fn limits ->
      for limit <- limits,
          do: if(limit["resets_at"], do: Map.put(limit, "resets_at", later), else: limit)
    end)
    |> Jason.encode!()
  end

  test "another account behind the token clears the Claude figures", %{
    credentials: path,
    now: now
  } do
    answer()
    Collector.collect_claude_api(credentials: path)

    Usage.record(%{
      harness: "claude-code",
      source: "status_line",
      observed_at: DateTime.utc_now(),
      windows: [
        %{window: "seven_day", label: "Weekly", minutes: 10_080, percent: 50, resets_at: nil}
      ]
    })

    write_login(path, %{"expiresAt" => now + @hour, "accountUuid" => "acct-2"})
    answer(200, Jason.encode!(%{"limits" => []}))
    Collector.collect_claude_api(credentials: path)

    assert [%{plan: "Max 20x", windows: []}] = Usage.current()
  end

  test "the token never reaches the log, the database or the tool", %{credentials: path, now: now} do
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})

    log =
      capture_log(fn ->
        answer()
        Collector.collect_claude_api(credentials: path)

        for {status, body} <- [{200, "{bad"}, {401, "{}"}, {429, "{}"}, {500, @token}] do
          answer(status, body)
          Collector.collect_claude_api(credentials: path)
        end

        Req.Test.stub(ClaudeApi, &Req.Test.transport_error(&1, :timeout))
        Collector.collect_claude_api(credentials: path)

        Req.Test.stub(ClaudeApi, fn _conn -> raise "boom #{@token}" end)
        Collector.collect_claude_api(credentials: path)

        write_login(path, %{"expiresAt" => now - 1})
        Collector.collect_claude_api(credentials: path)
      end)

    stored =
      inspect([
        Repo.all(Joseph.Usage.Harness),
        Repo.all(Joseph.Usage.Window),
        Repo.all(Joseph.Usage.Sample)
      ])

    {:ok, tool} = Tools.call(coordinator, "get_usage", %{})

    panel =
      render_component(JosephWeb.UsageComponent, %{
        id: "usage-menu",
        open: true
      })

    assert panel =~ "Fable weekly"

    for text <- [log, stored, Jason.encode!(tool), inspect(Usage.current()), panel] do
      refute text =~ "NEVER-SHOW-THIS-TOKEN"
      refute text =~ "ALSO-SECRET"
    end

    assert stored =~ "acct-1"
  end
end
