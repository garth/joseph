defmodule Joseph.Usage.ClaudeCodeTest do
  use ExUnit.Case, async: true

  alias Joseph.Usage.ClaudeCode

  @fixtures Path.expand("../../support/fixtures/usage", __DIR__)
  @seen ~U[2026-12-11 07:00:36Z]

  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!()

  defp tmp_dir do
    dir = Path.join(System.tmp_dir!(), "joseph-usage-cc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp limits(fun) do
    fixture("claude.json")
    |> update_in(["cachedUsageUtilization", "utilization", "limits"], fun)
  end

  defp cache(state) do
    ClaudeCode.cache(
      state["cachedUsageUtilization"],
      get_in(state, ["oauthAccount", "accountUuid"]),
      get_in(state, ["oauthAccount", "planDisplayName"])
    )
  end

  describe "the status line" do
    test "gives the five-hour and the weekly window" do
      assert {:ok, %{observed_at: @seen, readings: [five_hour, weekly]} = answer} =
               ClaudeCode.status_line(fixture("status_line.json"), @seen)

      refute Map.has_key?(answer, :account)

      assert five_hour == %{
               key: "five_hour",
               label: "5-hour",
               model: nil,
               window_minutes: 300,
               used_percent: 23.5,
               resets_at: ~U[2026-12-11 12:00:00Z]
             }

      assert %{key: "seven_day", label: "Weekly", used_percent: 65.0, window_minutes: 10_080} =
               weekly

      assert weekly.resets_at == ~U[2026-12-14 02:00:00Z]
    end

    test "leaves out a window Claude Code left out" do
      input = update_in(fixture("status_line.json")["rate_limits"], &Map.delete(&1, "five_hour"))
      assert {:ok, %{readings: [%{key: "seven_day"}]}} = ClaudeCode.status_line(input, @seen)
    end

    test "has nothing before the first reply and for an account with no subscription" do
      input = Map.delete(fixture("status_line.json"), "rate_limits")
      assert ClaudeCode.status_line(input, @seen) == :none
      assert ClaudeCode.status_line(%{"rate_limits" => nil}, @seen) == :none
      assert ClaudeCode.status_line(%{"rate_limits" => %{}}, @seen) == :none
    end

    test "refuses the whole answer when a window cannot be read" do
      good = fixture("status_line.json")["rate_limits"]["seven_day"]

      for limits <- [
            %{"five_hour" => "soon", "seven_day" => good},
            %{"five_hour" => %{"resets_at" => 1}, "seven_day" => good},
            %{"five_hour" => %{"used_percentage" => -1}, "seven_day" => good},
            %{
              "five_hour" => %{"used_percentage" => 5, "resets_at" => "soon"},
              "seven_day" => good
            },
            %{"something_new" => %{"used_percentage" => 5}}
          ] do
        assert ClaudeCode.status_line(%{"rate_limits" => limits}, @seen) ==
                 {:error, :unexpected_shape}
      end

      assert ClaudeCode.status_line(%{"rate_limits" => [1]}, @seen) == {:error, :unexpected_shape}
    end

    defp status_files(runtime, files) do
      for {session, age, content} <- files do
        dir = Path.join(runtime, session)
        File.mkdir_p!(dir)
        path = Path.join(dir, ClaudeCode.status_file())
        File.write!(path, if(is_binary(content), do: content, else: Jason.encode!(content)))
        File.touch!(path, System.os_time(:second) - age)
      end
    end

    test "the newest file with figures is the one read, with its time" do
      runtime = tmp_dir()

      status_files(runtime, [
        {"old", 300, fixture("status_line.json")},
        {"new", 60,
         put_in(fixture("status_line.json")["rate_limits"]["seven_day"]["used_percentage"], 71)},
        # A session that has had no reply yet has no limits to give.
        {"newest", 5, Map.delete(fixture("status_line.json"), "rate_limits")}
      ])

      assert {:ok, %{readings: readings, observed_at: observed_at}} =
               ClaudeCode.read_status_lines(runtime)

      assert %{used_percent: 71.0} = Enum.find(readings, &(&1.key == "seven_day"))
      assert_in_delta DateTime.diff(DateTime.utc_now(), observed_at), 60, 5
    end

    # Review 2: five newer files with no figures hid a sixth that had them.
    test "however many newer files have no figures, an older one with figures is read" do
      runtime = tmp_dir()

      empty =
        for n <- 1..6,
            do: {"empty-#{n}", n, %{"rate_limits" => if(rem(n, 2) == 0, do: %{}, else: nil)}}

      status_files(runtime, empty ++ [{"old", 600, fixture("status_line.json")}])

      assert {:ok, %{readings: [_, _]}} = ClaudeCode.read_status_lines(runtime)
    end

    test "no file gives nothing, and a newest file that is not an answer is an error" do
      runtime = tmp_dir()
      assert ClaudeCode.read_status_lines(runtime) == :none

      status_files(runtime, [
        {"old", 300, fixture("status_line.json")},
        {"new", 5, "{\"rate_lim"}
      ])

      assert ClaudeCode.read_status_lines(runtime) == {:error, :not_json}
    end

    test "a command that failed after the newest file was written makes the source fail" do
      runtime = tmp_dir()
      status_files(runtime, [{"s", 300, fixture("status_line.json")}])

      error = Path.join([runtime, "t", ClaudeCode.error_file()])
      File.mkdir_p!(Path.dirname(error))
      File.write!(error, "jq\n")
      File.touch!(error, System.os_time(:second) - 600)
      assert {:ok, _answer} = ClaudeCode.read_status_lines(runtime)

      File.touch!(error)
      assert ClaudeCode.read_status_lines(runtime) == {:error, :status_command_failed}
    end

    test "the command is given only when there is a jq" do
      assert ClaudeCode.status_line_command("/run/x", nil) == nil
      assert ClaudeCode.status_line_command("/run/x", "/bin/jq") =~ "'/bin/jq' -c"
    end

    # Runs the status line command as Claude Code would, with `input` on
    # its standard input, under a umask that lets anyone read a new file.
    defp run_command(dir, input, jq \\ System.find_executable("jq")) do
      file = Path.join(dir, "input")
      File.write!(file, input)
      command = "umask 022; { " <> ClaudeCode.status_line_command(dir, jq) <> "; } < \"$0\""
      System.cmd("sh", ["-c", command, file])
    end

    defp mode(path), do: File.stat!(path).mode |> Bitwise.band(0o777)

    @tag :jq
    test "the command saves the limits alone, for the server's user alone, and prints nothing" do
      dir = Path.join(tmp_dir(), "it's here")
      File.mkdir_p!(dir)
      saved = Path.join(dir, ClaudeCode.status_file())

      for input <- [
            Jason.encode!(fixture("status_line.json")),
            File.read!(Path.join(@fixtures, "status_line.json"))
          ] do
        File.rm(saved)
        assert {"", 0} = run_command(dir, input)

        assert %{"rate_limits" => limits} = text = saved |> File.read!() |> Jason.decode!()
        assert Map.keys(text) == ["rate_limits"]
        assert limits == fixture("status_line.json")["rate_limits"]

        refute File.read!(saved) =~ "transcript"
        assert mode(saved) == 0o600
      end

      assert {:ok, _answer} = ClaudeCode.status_line(Jason.decode!(File.read!(saved)), @seen)
      assert File.ls!(dir) |> Enum.sort() == ["input", ClaudeCode.status_file()]
    end

    # Review 2: the sed command took the rate_limits of an object nested
    # after the real one.
    @tag :jq
    test "the command takes the top-level limits, not those of an object inside" do
      dir = tmp_dir()

      input =
        ~s({"rate_limits":{"five_hour":{"used_percentage":23,"resets_at":1796990400}},) <>
          ~s("extension":{"rate_limits":{"five_hour":{"used_percentage":99}},"meta":"x"}})

      assert {"", 0} = run_command(dir, input)

      assert %{"rate_limits" => %{"five_hour" => %{"used_percentage" => 23}}} =
               dir |> Path.join(ClaudeCode.status_file()) |> File.read!() |> Jason.decode!()
    end

    # Review 2: a file made beforehand at 0644 stayed at 0644.
    @tag :jq
    test "the file ends at mode 0600 whatever mode it had" do
      dir = tmp_dir()
      saved = Path.join(dir, ClaudeCode.status_file())
      input = Jason.encode!(fixture("status_line.json"))

      run_command(dir, input)
      File.chmod!(saved, 0o644)
      assert {"", 0} = run_command(dir, input)
      assert mode(saved) == 0o600

      File.write!(saved, "old")
      File.chmod!(saved, 0o644)
      assert {"", 0} = run_command(dir, input)
      assert mode(saved) == 0o600
      assert File.read!(saved) =~ "rate_limits"
    end

    @tag :jq
    test "the command leaves the file alone when the figures have not changed" do
      dir = tmp_dir()
      saved = Path.join(dir, ClaudeCode.status_file())
      input = Jason.encode!(fixture("status_line.json"))

      run_command(dir, input)
      File.touch!(saved, 1_000_000_000)

      # Claude Code runs it again when the screen changes, such as when the
      # permission mode is switched, with the same figures.
      redrawn = Jason.encode!(put_in(fixture("status_line.json")["cost"]["total_lines_added"], 9))
      assert {"", 0} = run_command(dir, redrawn)
      assert File.stat!(saved, time: :posix).mtime == 1_000_000_000

      # Nothing to take leaves the file as it was.
      assert {"", 0} = run_command(dir, ~s({"model":{}}))
      assert {"", 0} = run_command(dir, ~s({"rate_limits":{}}))
      assert File.stat!(saved, time: :posix).mtime == 1_000_000_000

      changed =
        put_in(fixture("status_line.json")["rate_limits"]["five_hour"]["used_percentage"], 30)

      assert {"", 0} = run_command(dir, Jason.encode!(changed))
      assert File.stat!(saved, time: :posix).mtime > 1_000_000_000
      assert File.read!(saved) =~ ~s("used_percentage":30)
    end

    # Review 2: with sed missing the command wrote nothing, said nothing,
    # and the old file stayed.
    test "a command whose jq is gone removes its file and leaves an error" do
      dir = tmp_dir()
      saved = Path.join(dir, ClaudeCode.status_file())

      File.write!(
        saved,
        Jason.encode!(%{"rate_limits" => fixture("status_line.json")["rate_limits"]})
      )

      assert {"", 0} =
               run_command(dir, Jason.encode!(fixture("status_line.json")), "/nowhere/jq")

      refute File.exists?(saved)
      assert File.read!(Path.join(dir, ClaudeCode.error_file())) == "jq\n"
      assert ClaudeCode.read_status_lines(Path.dirname(dir)) == {:error, :status_command_failed}
    end

    @tag :jq
    test "input jq cannot read leaves an error, which the next good input clears" do
      dir = tmp_dir()
      error = Path.join(dir, ClaudeCode.error_file())

      assert {"", 0} = run_command(dir, "{not json")
      assert File.exists?(error)

      assert {"", 0} = run_command(dir, Jason.encode!(fixture("status_line.json")))
      refute File.exists?(error)
      assert File.exists?(Path.join(dir, ClaudeCode.status_file()))
    end

    test "a session's runtime folder, and the location that holds it, are the user's alone" do
      id = "usage-#{System.unique_integer([:positive])}"
      root = Joseph.Paths.get(:runtime)
      dir = Path.join(root, id)
      on_exit(fn -> File.rm_rf!(dir) end)

      # As they would be under a umask that lets others in.
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o755)
      File.chmod!(root, 0o755)

      assert Joseph.Paths.session_dir(:runtime, id) == dir
      assert mode(dir) == 0o700
      assert mode(root) == 0o700
    end
  end

  describe "the usage cache" do
    test "gives the weekly window and the limit for one model, with when it was fetched" do
      assert {:ok, %{readings: [weekly, fable], observed_at: observed_at} = answer} =
               cache(fixture("claude.json"))

      assert observed_at == DateTime.from_unix!(1_796_961_374_029, :millisecond)
      assert answer.account == "11111111-2222-3333-4444-555555555555"
      assert answer.plan == "Ultra"

      assert weekly == %{
               key: "seven_day",
               label: "Weekly",
               model: nil,
               window_minutes: 10_080,
               used_percent: 61.5,
               resets_at: ~U[2026-12-14 02:00:00Z]
             }

      assert %{
               key: "seven_day:fable",
               label: "Weekly · Fable",
               model: "fable",
               used_percent: 98.1,
               window_minutes: 10_080
             } = fable
    end

    test "reads the windows Claude Code names outright, such as the weekly one for Opus" do
      state =
        put_in(fixture("claude.json")["cachedUsageUtilization"]["utilization"], %{
          "five_hour" => %{"utilization" => 40, "resets_at" => "2026-12-11T12:00:00+00:00"},
          "seven_day_opus" => %{"utilization" => 80, "resets_at" => nil}
        })

      assert {:ok, %{readings: [five_hour, opus]}} = cache(state)

      assert %{key: "five_hour", used_percent: 40.0, resets_at: ~U[2026-12-11 12:00:00Z]} =
               five_hour

      assert %{key: "seven_day:opus", model: "opus", used_percent: 80.0, resets_at: nil} = opus
    end

    test "a session limit in the list is the five-hour window, and a kind not known is passed over" do
      state =
        limits(fn [plan, _fable] ->
          [
            plan,
            %{"kind" => "session", "group" => "session", "percent" => 12, "resets_at" => nil},
            %{"kind" => "monthly_spend", "percent" => 3},
            %{"percent" => 50}
          ]
        end)

      assert {:ok, %{readings: readings}} = cache(state)

      assert [{"five_hour", 12.0}, {"seven_day", 61.5}] ==
               Enum.map(readings, &{&1.key, &1.used_percent})
    end

    # Review 2: a scoped limit with its scope missing, empty or all null
    # was given the whole plan's key.
    test "a scoped limit whose scope is missing, empty or not understood refuses the cache" do
      for change <- [
            &Map.delete(&1, "scope"),
            &Map.put(&1, "scope", nil),
            &Map.put(&1, "scope", %{}),
            &Map.put(&1, "scope", %{"model" => nil, "surface" => nil}),
            &Map.put(&1, "scope", %{"model" => %{"id" => nil}}),
            &Map.put(&1, "scope", "Fable")
          ] do
        state = limits(fn [plan, fable] -> [plan, change.(fable)] end)
        assert cache(state) == {:error, :unexpected_shape}
      end
    end

    test "a limit for the whole plan with a model in its scope is that model's" do
      state =
        limits(fn [plan, fable] ->
          [plan, Map.put(fable, "kind", "weekly_other")]
        end)

      assert {:ok, %{readings: [_, %{key: "seven_day:fable"}]}} = cache(state)
    end

    test "two limits for one window, or a limit that cannot be read, refuse the cache" do
      for list <- [
            fn [plan, fable] -> [plan, plan, fable] end,
            fn [plan, fable] ->
              [Map.delete(plan, "percent") |> Map.delete("percent_precise"), fable]
            end,
            fn [plan, fable] -> [Map.put(plan, "resets_at", 12), fable] end,
            fn [plan, fable] -> [Map.put(plan, "kind", 7), fable] end,
            fn [plan, _fable] -> [plan, "nonsense"] end,
            fn _ -> %{"weekly" => 1} end
          ] do
        assert cache(limits(list)) == {:error, :unexpected_shape}
      end
    end

    test "a cache for another account is not used" do
      state = put_in(fixture("claude.json")["oauthAccount"]["accountUuid"], "someone-else")
      assert cache(state) == :none
    end

    test "no cache gives nothing, and one of another shape is an error" do
      assert ClaudeCode.cache(nil, nil, nil) == :none
      assert ClaudeCode.cache(%{"fetchedAtMs" => "x"}, nil, nil) == {:error, :unexpected_shape}
      assert ClaudeCode.cache([1, 2], nil, nil) == {:error, :unexpected_shape}

      cached = fixture("claude.json")["cachedUsageUtilization"]
      assert ClaudeCode.cache(cached, 7, nil) == {:error, :unexpected_shape}

      assert {:ok, %{readings: []}} =
               ClaudeCode.cache(%{"fetchedAtMs" => 1, "utilization" => %{"x" => 1}}, nil, nil)
    end

    test "is read from the state file" do
      dir = tmp_dir()
      path = Path.join(dir, ".claude.json")
      File.cp!(Path.join(@fixtures, "claude.json"), path)

      assert {:ok, %{readings: [_, _], account: "11111111-2222-3333-4444-555555555555"}} =
               ClaudeCode.read_cache(path)

      assert ClaudeCode.read_cache(Path.join(dir, "missing.json")) == :none
    end

    test "takes only the cache and the account's ID and plan out of a state file with secrets in it" do
      dir = tmp_dir()
      path = Path.join(dir, ".claude.json")

      # Claude Code writes the file with line breaks, and a large one has
      # its projects first, here with strings that look like JSON.
      state =
        fixture("claude.json")
        |> Map.put("primaryApiKey", "sk-ant-secret")
        |> Map.put("mcpServers", %{"x" => %{"env" => %{"TOKEN" => "mcp-secret"}}})
        |> put_in(["oauthAccount", "emailAddress"], "someone-secret@example.com")

      projects = %{
        "/work/\"quoted\" {path}" => %{"history" => String.duplicate("{[\"\\", 40_000)}
      }

      text =
        "{\n  \"projects\": " <>
          Jason.encode!(projects) <>
          ",\n" <> (state |> Jason.encode!(pretty: true) |> String.trim_leading("{"))

      File.write!(path, text)

      paths = [
        ["cachedUsageUtilization"],
        ["oauthAccount", "accountUuid"],
        ["oauthAccount", "planDisplayName"]
      ]

      assert {:ok, found} = Joseph.Usage.JsonScan.values(path, paths)
      assert Enum.sort(Map.keys(found)) == Enum.sort(paths)
      refute Enum.any?(Map.values(found), &(&1 =~ "secret"))
      assert found[["oauthAccount", "planDisplayName"]] == ~s("Ultra")

      assert Jason.decode!(found[["cachedUsageUtilization"]]) ==
               state["cachedUsageUtilization"]

      assert {:ok, %{readings: [_, _]}} = ClaudeCode.read_cache(path)

      # A compact file, with the values in another order, is read the same.
      File.write!(path, Jason.encode!(Map.put(state, "projects", projects)))
      assert {:ok, %{readings: [_, _]}} = ClaudeCode.read_cache(path)
    end

    test "a state file that is not well-formed JSON gives an error and no values" do
      dir = tmp_dir()
      path = Path.join(dir, ".claude.json")
      File.write!(path, Jason.encode!(fixture("claude.json")) <> "x")
      assert ClaudeCode.read_cache(path) == {:error, :not_json}
    end
  end
end
