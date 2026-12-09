defmodule Joseph.Schedules.ScheduleTest do
  use ExUnit.Case, async: true

  alias Joseph.Schedules.Schedule

  @spec_example """
  ---
  id: weekly-deps
  when: "0 7 * * MON"        # or: every: 6h / at: 2026-12-20T09:00
  tz: America/Toronto
  action: new-session        # new-session | send-to-session
  workspace: { type: repo, repo: albaticket }
  harness: claude-code
  overlap: skip              # skip | queue | parallel
  missed: run-once           # skip | run-once | run-all
  report: digest             # digest | interrupt | silent-unless-attention
  ---
  Check for outdated NuGet and npm packages, update patch
  versions, run the tests, and open a PR if they pass.
  """

  defp file(front_matter, body \\ "Do the thing.") do
    "---\n" <> front_matter <> "\n---\n" <> body <> "\n"
  end

  defp problems(id \\ "nightly", text) do
    assert {:error, problems} = Schedule.parse(id, text)
    problems
  end

  describe "parse/2" do
    test "reads the example in the design spec" do
      assert {:ok, schedule} = Schedule.parse("weekly-deps", @spec_example)

      assert schedule.id == "weekly-deps"
      assert schedule.trigger == {:cron, "0 7 * * MON"}
      assert schedule.tz == "America/Toronto"
      assert schedule.action == "new-session"
      assert schedule.workspace == %{type: "repo", repo: "albaticket"}
      assert schedule.harness == "claude-code"
      assert schedule.overlap == "skip"
      assert schedule.missed == "run-once"
      assert schedule.report == "digest"
      refute schedule.paused
      assert schedule.prompt =~ "Check for outdated NuGet"
      assert schedule.prompt =~ "open a PR if they pass."
    end

    test "fills in what a file leaves out" do
      assert {:ok, schedule} = Schedule.parse("nightly", file("every: 6h"))

      assert schedule.trigger == {:every, 6 * 3600}
      assert schedule.tz == "Etc/UTC"
      assert schedule.action == "new-session"
      assert schedule.workspace == nil
      assert schedule.harness == nil
      assert schedule.overlap == "skip"
      assert schedule.missed == "run-once"
      assert schedule.report == "digest"
      assert schedule.prompt == "Do the thing."
    end

    test "reads a model and effort, and allows them only with new-session" do
      assert {:ok, %{model: "opus", effort: "high"}} =
               Schedule.parse("nightly", file("every: 1d\nmodel: opus\neffort: high"))

      assert {:ok, %{model: "default", effort: nil}} =
               Schedule.parse("nightly", file("every: 1d\nmodel: default"))

      assert problems(file("every: 1d\nmodel: 7")) == [
               "model must be a name such as default, not 7"
             ]

      assert problems(file("every: 1d\naction: send-to-session\nsession: ops\neffort: low")) == [
               "effort only goes with action: new-session"
             ]
    end

    test "reads a single time, with or without seconds" do
      assert {:ok, %{trigger: {:at, ~N[2026-12-20 09:00:00]}}} =
               Schedule.parse("once", file("at: 2026-12-20T09:00"))

      assert {:ok, %{trigger: {:at, ~N[2026-12-20 09:00:30]}}} =
               Schedule.parse("once", file("at: \"2026-12-20 09:00:30\""))
    end

    test "reads a message for a session" do
      text = file("every: 1d\naction: send-to-session\nsession: ops\npaused: true")

      assert {:ok, schedule} = Schedule.parse("ops-check", text)
      assert schedule.action == "send-to-session"
      assert schedule.session == "ops"
      assert schedule.paused
    end

    test "reads each kind of workspace" do
      for {yaml, expected} <- [
            {"{ type: scratch }", %{type: "scratch"}},
            {"{ type: none }", %{type: "none"}},
            {"{ type: named, name: research/espresso }",
             %{type: "named", name: "research/espresso"}},
            {"{ type: repo, repo: joseph, branch: deps }",
             %{type: "repo", repo: "joseph", branch: "deps"}},
            {"{ type: repo, repo: joseph, lane: direct }",
             %{type: "repo", repo: "joseph", lane: "direct"}},
            {"{ type: repo, repo: joseph, lane: branch, branch: deps }",
             %{type: "repo", repo: "joseph", lane: "branch", branch: "deps"}}
          ] do
        assert {:ok, %{workspace: ^expected}} =
                 Schedule.parse("nightly", file("every: 1h\nworkspace: #{yaml}"))
      end
    end

    test "gives a version that follows the text" do
      {:ok, one} = Schedule.parse("nightly", file("every: 6h"))
      {:ok, same} = Schedule.parse("nightly", file("every: 6h"))
      {:ok, other} = Schedule.parse("nightly", file("every: 6h", "Do another thing."))

      assert one.version == same.version
      assert one.version != other.version
    end

    test "refuses a name that cannot be an ID" do
      for id <- ["Weekly", "weekly deps", "-x", "", "a/b", "weekly.sync-conflict"] do
        assert [problem] = problems(id, file("every: 6h"))
        assert problem =~ "cannot be a schedule's ID"
      end
    end

    test "refuses an id that differs from the file's name" do
      assert [problem] = problems("nightly", file("id: daily\nevery: 6h"))
      assert problem =~ ~s(id is "daily")
    end

    test "needs front matter and text" do
      assert [problem] = problems("Just some words.\n")
      assert problem =~ "front matter"

      assert [problem] = problems("---\nevery: 6h\n---\n")
      assert problem =~ "text below the front matter"
    end

    test "says what is wrong with YAML that cannot be read" do
      assert [problem] = problems(file("every: [6h"))
      assert problem =~ "front matter: "

      assert [problem] = problems(file("- every"))
      assert problem =~ "mapping"
    end

    test "needs exactly one of when, every and at" do
      assert [problem] = problems(file("tz: Europe/London"))
      assert problem =~ "one of when, every and at is needed"

      assert [problem] = problems(file("every: 6h\nat: 2026-12-20T09:00"))
      assert problem =~ "only one of"
    end

    test "refuses a time it cannot read" do
      assert [problem] = problems(file("when: \"0 7 * *\""))
      assert problem =~ "five fields"

      assert [problem] = problems(file("when: 7"))
      assert problem =~ "five fields"

      for every <- ["6", "0h", "soon", "6 h"] do
        assert [problem] = problems(file("every: #{every}"))
        assert problem =~ "every must be a time"
      end

      for at <- ["tomorrow", "2026-12-20", "2026-12-20T09:00+01:00", "2026-13-40T09:00"] do
        assert [problem] = problems(file("at: #{at}"))
        assert problem =~ "at must be a date and time"
      end

      assert [problem] = problems(file("every: 6h\ntz: \"Toronto time\""))
      assert problem =~ "tz must be the name of a time zone"
    end

    test "refuses a value that is not one of the choices" do
      for key <- ~w(action overlap missed report) do
        assert [problem] = problems(file("every: 6h\n#{key}: sometimes"))
        assert problem =~ "#{key} must be one of"
      end

      assert [problem] = problems(file("every: 6h\npaused: perhaps"))
      assert problem =~ "paused must be true or false"
    end

    test "refuses a key it does not know, so a misspelling shows" do
      assert [problem] = problems(file("every: 6h\noverlp: queue"))
      assert problem =~ "overlp is not a key a schedule has"
    end

    test "checks that the action has what it needs and no more" do
      assert [problem] = problems(file("every: 6h\naction: send-to-session"))
      assert problem =~ "session is needed"

      assert [problem] = problems(file("every: 6h\nsession: ops"))
      assert problem =~ "session only goes with action: send-to-session"

      text = file("every: 6h\naction: send-to-session\nsession: ops\nworkspace: { type: none }")
      assert [problem] = problems(text)
      assert problem =~ "workspace only goes with action: new-session"
    end

    test "refuses a workspace that could not be made" do
      for {yaml, message} <- [
            {"scratch", "workspace must be a mapping with a type"},
            {"{ type: cloud }", "workspace.type must be one of"},
            {"{ type: repo }", "workspace.repo is needed"},
            {"{ type: named }", "workspace.name is needed"},
            {"{ type: scratch, repo: joseph }", "workspace of type scratch has no repo"},
            {"{ type: repo, repo: joseph, branch: 3 }", "workspace.branch must be a string"},
            {"{ type: repo, repo: joseph, lane: trunk }",
             "workspace.lane must be branch or direct"},
            {"{ type: repo, repo: joseph, lane: direct, branch: deps }",
             "the direct lane works on the repository's default branch, so it takes no branch"},
            {"{ type: scratch, lane: direct }", "workspace of type scratch has no lane"},
            {"{ type: named, name: notes, lane: branch }", "workspace of type named has no lane"}
          ] do
        assert [problem] = problems(file("every: 6h\nworkspace: #{yaml}"))
        assert problem =~ message
      end
    end

    test "refuses a cron expression that means nothing and a zone that does not exist" do
      for cron <- ["61 7 * * *", "0 7 * * FUNDAY", "0 7 32 * *"] do
        assert [problem] = problems(file("when: \"#{cron}\""))
        assert problem =~ "when must be a cron expression"
      end

      for zone <- ["Europe/Londn", "Toronto", "EST5EDT4"] do
        assert [problem] = problems(file("every: 6h\ntz: #{zone}"))
        assert problem =~ "tz must be the name of a time zone in the IANA database"
      end
    end

    test "reads an at that ends in Z as an instant in UTC" do
      assert {:ok, schedule} = Schedule.parse("x", file("at: 2026-12-20T14:00:00Z"))
      assert schedule.trigger == {:at, ~U[2026-12-20 14:00:00Z]}

      assert {:ok, schedule} = Schedule.parse("x", file("at: 2026-12-20T09:00"))
      assert schedule.trigger == {:at, ~N[2026-12-20 09:00:00]}
    end

    test "reports every problem at once" do
      assert [_, _, _] = problems(file("when: never\noverlap: maybe\nreport: loudly"))
    end
  end
end
