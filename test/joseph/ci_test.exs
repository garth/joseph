defmodule Joseph.CiTest do
  @moduledoc """
  Tests the scripts that decide what GitHub tests on a pull request and
  whether it passed (`.github/workflows/ci.yml`, docs/ci.md). Each has to
  fail when it cannot tell: a script that says nothing must never read as
  a pass.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @workflow Path.join(@root, ".github/workflows/ci.yml")
  @changes Path.join(@root, ".github/changes.sh")
  @gate Path.join(@root, ".github/gate.sh")
  @javascript Path.join(@root, ".github/javascript-tests.sh")

  defp workflow, do: YamlElixir.read_from_file!(@workflow)

  # The jobs "CI passed" waits for, each with the result given, or
  # "success".
  defp needs(results \\ %{}, changed \\ %{"code" => "true", "nix" => "true"}) do
    for job <- workflow()["jobs"]["passed"]["needs"], into: %{} do
      outputs = if job == "changes", do: changed, else: %{}
      {job, %{"result" => Map.get(results, job, "success"), "outputs" => outputs}}
    end
  end

  # The gate's verdict on `input`, and what it printed.
  defp gate(input) do
    input = if is_binary(input), do: input, else: Jason.encode!(input)
    file = Path.join(System.tmp_dir!(), "joseph-gate-#{System.unique_integer([:positive])}")
    File.write!(file, input)

    try do
      {output, status} =
        System.cmd("bash", ["-c", ~s("$0" < "$1"), @gate, file], stderr_to_stdout: true)

      {status == 0, output}
    after
      File.rm(file)
    end
  end

  describe "the workflow" do
    test "has every job among those that CI passed waits for" do
      jobs = workflow()["jobs"]
      assert Enum.sort(jobs["passed"]["needs"]) == Enum.sort(Map.keys(jobs) -- ["passed"])
      # It runs when another job failed or was cancelled, too.
      assert jobs["passed"]["if"] == "always()"
    end

    test "starts every step with the bash that fails on a failed pipe" do
      assert workflow()["defaults"]["run"]["shell"] == "bash"
    end

    test "writes what changed with no pipe that could hide a failure" do
      [step] =
        for step <- workflow()["jobs"]["changes"]["steps"], step["id"] == "changes", do: step

      assert step["run"] == ~s(.github/changes.sh "$BASE" >> "$GITHUB_OUTPUT")
    end

    test "takes no cache key from a variable that only the runner's shell has" do
      for file <- [@workflow, Path.join(@root, ".github/actions/setup/action.yml")],
          {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          String.contains?(line, "${{") do
        refute line =~ "env.ImageOS", "#{Path.relative_to(file, @root)}:#{number}"
      end
    end

    test "gives every job that runs node the same one" do
      versions =
        for {_name, job} <- workflow()["jobs"],
            %{"uses" => "actions/setup-node@" <> _, "with" => with} <- job["steps"],
            do: with["node-version"]

      assert [_one] = Enum.uniq(versions)
    end

    @tag :jq
    test "leaves a job out only on an answer that the gate knows" do
      # Each job that can be skipped is skipped on one answer of `changes`,
      # which that job passes on.
      jobs = workflow()["jobs"]

      by_answer =
        for {name, %{"if" => condition}} <- jobs, name != "passed" do
          assert [_, answer] =
                   Regex.run(~r/\Aneeds\.changes\.outputs\.(\w+) == 'true'\z/, condition)

          assert jobs["changes"]["outputs"][answer] == "${{ steps.changes.outputs.#{answer} }}"
          {answer, name}
        end
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      # With that answer false the gate wants those jobs skipped, and with
      # no answer it fails.
      for {answer, names} <- by_answer do
        skipped = Map.new(names, &{&1, "skipped"})
        changed = %{"code" => "true", "nix" => "true"}
        assert {true, _} = gate(needs(skipped, Map.put(changed, answer, "false")))
        assert {false, _} = gate(needs(skipped, Map.delete(changed, answer)))
      end
    end
  end

  describe "the gate" do
    @describetag :jq

    test "passes when every job passed" do
      assert {true, output} = gate(needs())
      assert output =~ "CI passed."
    end

    test "passes when jobs were skipped because nothing they test changed" do
      skipped = %{"test" => "skipped", "javascript" => "skipped", "nix" => "skipped"}
      assert {true, _} = gate(needs(skipped, %{"code" => "false", "nix" => "false"}))

      assert {true, _} =
               gate(needs(%{"nix" => "skipped"}, %{"code" => "true", "nix" => "false"}))
    end

    test "fails when a job failed, was cancelled or was skipped with something to test" do
      for job <- workflow()["jobs"]["passed"]["needs"],
          result <- ["failure", "cancelled", "skipped", "", "neutral"] do
        assert {false, output} = gate(needs(%{job => result})), "#{job}: #{result}"
        assert output =~ "CI did not pass"
      end
    end

    test "fails when what changed is missing, empty or anything but true and false" do
      skipped = %{"test" => "skipped", "javascript" => "skipped", "nix" => "skipped"}

      for changed <- [
            %{},
            %{"code" => "", "nix" => ""},
            %{"code" => "false"},
            %{"code" => "false", "nix" => "no"},
            %{"code" => false, "nix" => false},
            %{"code" => "False", "nix" => "false"},
            %{"code" => "false\n", "nix" => "false"},
            nil,
            "false"
          ] do
        assert {false, _} = gate(needs(skipped, changed)), inspect(changed)
      end
    end

    test "fails when a job ran that had nothing to test" do
      assert {false, _} = gate(needs(%{}, %{"code" => "true", "nix" => "false"}))
    end

    test "fails for a job it does not know, and for one that is missing" do
      assert {false, _} = gate(Map.put(needs(), "extra", %{"result" => "success"}))
      for job <- Map.keys(needs()), do: assert({false, _} = gate(Map.delete(needs(), job)))
    end

    test "fails for an input that it cannot read" do
      for input <- ["", "{}", "[]", "null", "true", "not JSON", ~s({"changes":)] do
        assert {false, _} = gate(input), inspect(input)
      end
    end

    test "prints nothing of a result or an answer that it did not expect" do
      command = "::add-mask::true"
      results = needs(%{"nix" => command}, %{"code" => command, "nix" => "true"})
      assert {false, output} = gate(results)
      refute output =~ "::"
      refute output =~ "add-mask"
    end
  end

  describe "what changed" do
    # A repository with one commit, and a second that adds `files`.
    defp repository(dir, files) do
      File.mkdir_p!(dir)
      git!(dir, ["init", "--quiet", "-b", "main"])
      git!(dir, ["config", "user.name", "Test"])
      git!(dir, ["config", "user.email", "test@example.invalid"])
      git!(dir, ["commit", "--quiet", "--allow-empty", "-m", "one"])

      for file <- files do
        path = Path.join(dir, file)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "x\n")
      end

      git!(dir, ["add", "--all"])
      git!(dir, ["commit", "--quiet", "--allow-empty", "-m", "two"])
      dir
    end

    defp git!(dir, args) do
      {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
      output
    end

    # The script's answer in `dir`: its status, what it printed for the
    # workflow and what it printed for the log.
    defp changes(dir, base \\ "HEAD^1") do
      log = Path.join(dir, ".git/changes.log")

      {output, status} =
        System.cmd("bash", ["-c", ~s("$0" "$1" 2> "$2"), @changes, base, log], cd: dir)

      {status, output, File.read!(log)}
    end

    @tag :tmp_dir
    test "says code for code, and nothing for documentation alone", %{tmp_dir: dir} do
      for {files, code, nix} <- [
            {["docs/ci.md", "README.md", "LICENSE.md", ".claude/skills/a/SKILL.md"], false,
             false},
            {[], false, false},
            {["test/joseph/a_test.exs"], true, false},
            {["docs/ci.md", "android/app/build.gradle"], true, false},
            {["Makefile"], true, false},
            {[".github/gate.sh"], true, false},
            # What the release is built from, as nix/package.nix lists it.
            {["lib/joseph/a.ex"], true, true},
            {["assets/css/app.css"], true, true},
            {["priv/repo/migrations/1_a.exs"], true, true},
            {["config/runtime.exs"], true, true},
            {[".formatter.exs"], true, true},
            {["mix.lock"], true, true},
            {["nix/module.nix"], true, true},
            {["flake.lock"], true, true},
            {[".github/workflows/ci.yml"], true, true}
          ] do
        repo = repository(Path.join(dir, "#{System.unique_integer([:positive])}"), files)

        assert {0, output, _log} = changes(repo)
        assert output == "code=#{code}\nnix=#{nix}\n", inspect(files)
      end
    end

    @tag :tmp_dir
    test "reads a name as it is, whatever is in it", %{tmp_dir: dir} do
      # git puts a name like these in quotes unless asked not to, and then
      # it begins with a quote and not with `nix/`.
      for file <- ["nix/tests/a b\tc.nix", "nix/tést.nix", "lib/a\nb.ex"] do
        repo = repository(Path.join(dir, "#{System.unique_integer([:positive])}"), [file])
        assert {0, "code=true\nnix=true\n", _log} = changes(repo), inspect(file)
      end
    end

    @tag :tmp_dir
    test "prints no name of a file", %{tmp_dir: dir} do
      # A name that the runner would take for a command of its own.
      files = ["::add-mask::true", "::set-output name=code::false", "docs/::error::x.md"]
      repo = repository(dir, files)

      assert {0, "code=true\nnix=false\n", log} = changes(repo)
      assert log == "3 files changed\n"
    end

    @tag :tmp_dir
    test "fails, and answers nothing, without a base to compare with", %{tmp_dir: dir} do
      repo = repository(dir, ["lib/a.ex"])

      for base <- ["0000000000000000000000000000000000000000", "no-such-commit", ""] do
        assert {status, "", _log} = changes(repo, base)
        assert status != 0
      end

      # And with no base named at all.
      assert {_output, status} = System.cmd("bash", [@changes], cd: repo, stderr_to_stdout: true)
      assert status != 0
    end
  end

  describe "the JavaScript tests' script" do
    @describetag :node_script
    @describetag :tmp_dir

    defp javascript(dir, tests) do
      File.write!(Path.join(dir, "a.test.mjs"), ~s(import test from "node:test";\n) <> tests)
      System.cmd("bash", [@javascript, dir], stderr_to_stdout: true)
    end

    test "passes when tests ran and none was skipped", %{tmp_dir: dir} do
      assert {output, 0} = javascript(dir, ~s|test("a", () => {});|)
      assert output =~ "JavaScript tests passed: 1."
    end

    test "fails when there is no test", %{tmp_dir: dir} do
      assert {output, status} = System.cmd("bash", [@javascript, dir], stderr_to_stdout: true)
      assert status != 0
      assert output =~ "No JavaScript test ran."
    end

    test "fails when a test was skipped, whatever the tests print", %{tmp_dir: dir} do
      tests = """
      test("a", () => { console.log("ℹ skipped 0"); });
      test("b", { skip: "no browser" }, () => {});
      """

      assert {output, status} = javascript(dir, tests)
      assert status != 0
      assert output =~ "JavaScript tests skipped: 1."
    end

    test "fails when a test failed", %{tmp_dir: dir} do
      assert {output, status} = javascript(dir, ~s|test("a", () => { throw new Error("no"); });|)
      assert status != 0
      assert output =~ "The JavaScript tests failed."
    end
  end
end
