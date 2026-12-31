defmodule Joseph.Harness.OpenCode.ProjectFilesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Joseph.Harness.OpenCode.ProjectFiles
  alias Joseph.Workspaces.Git.Dirs

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-oc-project-#{System.unique_integer([:positive])}")
    project = Path.join(dir, "home/project")
    File.mkdir_p!(Path.join(project, "below/deeper"))
    on_exit(fn -> File.rm_rf!(dir) end)
    {_, 0} = System.cmd("git", ["init", "-q", project])
    dir = Dirs.real(dir)

    %{
      dir: dir,
      project: Path.join(dir, "home/project"),
      env: %{"HOME" => Path.join(dir, "home"), "CLAUDE_CONFIG_DIR" => ""}
    }
  end

  defp write(dir, name, text) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp from(path, text), do: "Instructions from: #{path}\n#{text}"

  test "the rules are those of each folder up to the root of the checkout, the nearest first",
       %{project: project, dir: dir, env: env} do
    write(dir, "home/CLAUDE.md", "Above.")
    write(project, "CLAUDE.md", "Root.")
    write(project, "below/deeper/CLAUDE.md", "Deeper.")

    assert ProjectFiles.rules(Path.join(project, "below/deeper"), env) ==
             from("#{project}/below/deeper/CLAUDE.md", "Deeper.") <>
               "\n\n" <> from("#{project}/CLAUDE.md", "Root.")

    assert ProjectFiles.rules(project, env) == from("#{project}/CLAUDE.md", "Root.")
  end

  test "a file that leads out is left out by itself, and says so in the log",
       %{project: project, dir: dir, env: env} do
    write(dir, "elsewhere/CLAUDE.md", "Elsewhere.")
    write(project, "CLAUDE.md", "Root.")
    below = Path.join(project, "below/CLAUDE.md")
    File.ln_s!("../../../elsewhere/CLAUDE.md", below)

    log =
      capture_log(fn ->
        assert ProjectFiles.rules(Path.join(project, "below"), env) ==
                 from("#{project}/CLAUDE.md", "Root.")
      end)

    assert log =~ below

    # So is another name for a file, and one that is not text.
    File.rm!(below)
    File.ln!(Path.join(dir, "elsewhere/CLAUDE.md"), below)
    write(project, "CLAUDE.md", <<255, 254>>)

    capture_log(fn -> assert ProjectFiles.rules(Path.join(project, "below"), env) == nil end)
  end

  test "the worker is told of a file that is too large to be given",
       %{project: project, env: env} do
    write(project, "CLAUDE.md", String.duplicate("Rule.\n", 200_000))

    capture_log(fn ->
      rules = ProjectFiles.rules(project, env)
      assert rules =~ from("#{project}/CLAUDE.md", "(The Joseph server left this file out")
      refute rules =~ "Rule."
    end)
  end

  test "links inside the project are followed, and no file is given twice",
       %{project: project, env: env} do
    write(project, "docs/rules.md", "Rules.")
    File.ln_s!("docs/rules.md", Path.join(project, "CLAUDE.md"))
    File.ln_s!("../docs/rules.md", Path.join(project, "below/CLAUDE.md"))
    below = Path.join(project, "below")
    assert ProjectFiles.rules(below, env) == from("#{below}/CLAUDE.md", "Rules.")

    # OpenCode reads this one itself.
    File.ln_s!("docs/rules.md", Path.join(project, "AGENTS.md"))
    assert ProjectFiles.rules(below, env) == nil
  end

  test "the user's own files are personal wherever the project is", %{dir: dir, env: env} do
    home = Path.join(dir, "home")
    write(home, ".claude/CLAUDE.md", "Personal.")
    write(home, ".claude/skills/mine/SKILL.md", "Mine.")
    File.ln_s!(".claude/CLAUDE.md", Path.join(home, "CLAUDE.md"))

    capture_log(fn ->
      assert ProjectFiles.rules(home, env) == nil
      assert ProjectFiles.skills(home, env) == []
    end)

    config = Path.join(dir, "config")
    write(dir, "real/CLAUDE.md", "Personal.")
    File.mkdir_p!(config)
    File.ln_s!("../real/CLAUDE.md", Path.join(config, "CLAUDE.md"))
    personal = ProjectFiles.personal(home, Map.put(env, "CLAUDE_CONFIG_DIR", config))

    for path <- [
          Path.join(home, ".claude/CLAUDE.md"),
          Path.join(home, ".claude/skills"),
          Path.join(config, "CLAUDE.md"),
          Path.join(dir, "real/CLAUDE.md"),
          Path.join(dir, "CLAUDE.md")
        ],
        do: assert(path in personal, path)

    refute Path.join(home, "CLAUDE.md") in personal
  end

  test "the skill folders are given by their full paths, the nearest last",
       %{project: project, dir: dir, env: env} do
    File.mkdir_p!(Path.join(project, ".claude/skills"))
    File.mkdir_p!(Path.join(project, "below/.claude/skills"))
    File.mkdir_p!(Path.join(dir, "elsewhere/skills"))
    below = Path.join(project, "below")

    assert ProjectFiles.skills(below, env) ==
             [Path.join(project, ".claude/skills"), Path.join(below, ".claude/skills")]

    File.rm_rf!(Path.join(below, ".claude"))
    File.ln_s!("../../../elsewhere", Path.join(below, ".claude"))

    log =
      capture_log(fn ->
        assert ProjectFiles.skills(below, env) == [Path.join(project, ".claude/skills")]
      end)

    assert log =~ Path.join(below, ".claude/skills")
  end

  test "nothing is given when the operator has turned the project's settings off",
       %{project: project, env: env} do
    write(project, "CLAUDE.md", "Root.")
    File.mkdir_p!(Path.join(project, ".claude/skills"))

    for {off?, set} <- [
          {true, %{"OPENCODE_DISABLE_PROJECT_CONFIG" => "1"}},
          {true, %{"OPENCODE_CONFIG_PROJECT_DISABLE" => "TRUE"}},
          {false, %{"OPENCODE_DISABLE_PROJECT_CONFIG" => "0"}},
          {false,
           %{"OPENCODE_CONFIG_PROJECT_DISABLE" => "0", "OPENCODE_DISABLE_PROJECT_CONFIG" => "1"}}
        ] do
      env = Map.merge(env, set)
      assert ProjectFiles.rules(project, env) == nil == off?, inspect(set)
      assert ProjectFiles.skills(project, env) == [] == off?, inspect(set)
    end
  end
end
