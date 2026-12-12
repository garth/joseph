defmodule Joseph.Harness.Copilot.ForcePushTest do
  # Runs the preToolUse script Copilot workers get, with sh and grep, on
  # the JSON Copilot gives a hook.
  use ExUnit.Case, async: true

  alias Joseph.Harness.Copilot

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-force-push-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    script = Path.join(dir, "force-push.sh")
    File.write!(script, Copilot.force_push_script())
    on_exit(fn -> File.rm_rf!(dir) end)
    %{script: script, dir: dir}
  end

  # What the hook prints and its exit status for a call of `tool` with
  # `command`, as Copilot's preToolUse input has it.
  defp hook(%{script: script, dir: dir}, command, tool) do
    input =
      Jason.encode!(%{
        sessionId: "s",
        cwd: "/srv/work",
        toolCallId: "call_1",
        toolName: tool,
        toolArgs: %{command: command, description: "Push"}
      })

    file = Path.join(dir, "input.json")
    File.write!(file, input)
    System.cmd("sh", ["-c", "sh \"$1\" < \"$2\"", "sh", script, file])
  end

  defp refused?(context, command, tool \\ "bash") do
    case hook(context, command, tool) do
      {"", 0} ->
        false

      {output, 0} ->
        assert %{"permissionDecision" => "deny", "permissionDecisionReason" => reason} =
                 Jason.decode!(output)

        assert reason =~ "request_input"
        true
    end
  end

  test "a force push is refused wherever the flag stands", context do
    for command <- [
          "git push --force origin main",
          "git push -f",
          "git push origin main -f",
          "git push origin main --force",
          "git push --force-with-lease origin main",
          "git push --force-with-lease=main:abc123 origin main",
          "git push --force-if-includes origin main",
          "git push -uf origin main",
          "git push origin +main",
          "git push origin +HEAD:refs/heads/main",
          "git -C /srv/repo push --force origin main",
          "cd repo && git push origin main --force",
          ~s(git commit -m "wip" && git push -f origin main)
        ] do
      assert refused?(context, command), command
    end
  end

  test "a push that would skip git's hooks, or a change to where git finds them, is refused",
       context do
    for command <- [
          "git push --no-verify origin main",
          "git -c core.hooksPath=/dev/null push origin main",
          "git config core.hooksPath .githooks",
          "GIT_CONFIG_COUNT=0 git push origin main",
          "unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0",
          "export GIT_CONFIG_PARAMETERS=x"
        ] do
      assert refused?(context, command), command
    end

    refute refused?(context, "git commit --no-verify -m wip")
  end

  test "an ordinary push and other commands go through", context do
    for command <- [
          "git push origin main",
          "git push -u origin feature-f",
          "git push --follow-tags origin main",
          "git push origin main --set-upstream",
          "git push origin a+b",
          "git fetch -f && git push origin main",
          "git status --short",
          "rm -f build.log"
        ] do
      refute refused?(context, command), command
    end
  end

  test "only shell tools are looked at", context do
    assert refused?(context, "git push -f", "write_bash")
    refute refused?(context, "git push -f", "view")
    refute refused?(context, "git push -f", "joseph-complete_task")
  end

  test "the hooks' setting comes after the server's own, all of them written out" do
    server = %{
      "GIT_CONFIG_COUNT" => "2",
      "GIT_CONFIG_KEY_0" => "user.name",
      "GIT_CONFIG_VALUE_0" => "Server",
      "GIT_CONFIG_KEY_1" => "core.hooksPath",
      "GIT_CONFIG_VALUE_1" => "/srv/hooks"
    }

    assert Copilot.git_hooks_env("/run/joseph/x/git-hooks", server) ==
             Map.merge(server, %{
               "GIT_CONFIG_COUNT" => "3",
               "GIT_CONFIG_KEY_2" => "core.hooksPath",
               "GIT_CONFIG_VALUE_2" => "/run/joseph/x/git-hooks"
             })

    # A count with a slot missing keeps only the slots before the gap.
    assert Copilot.git_hooks_env("/h", %{
             "GIT_CONFIG_COUNT" => "2",
             "GIT_CONFIG_KEY_1" => "a.b",
             "GIT_CONFIG_VALUE_1" => "c"
           }) == %{
             "GIT_CONFIG_COUNT" => "1",
             "GIT_CONFIG_KEY_0" => "core.hooksPath",
             "GIT_CONFIG_VALUE_0" => "/h"
           }
  end

  test "input that is not what Copilot sends lets the call through", %{dir: dir, script: script} do
    file = Path.join(dir, "input.json")
    File.write!(file, "not json")
    assert {"", 0} = System.cmd("sh", ["-c", "sh \"$1\" < \"$2\"", "sh", script, file])
  end

  describe "the git hooks" do
    # A repository with a remote, whose git runs with the hooks a worker
    # gets, through the same environment.
    setup %{dir: dir} do
      hooks = Path.join(dir, "git-hooks")
      File.mkdir_p!(hooks)

      for name <- ~w(pre-push pre-commit) do
        File.write!(Path.join(hooks, name), Copilot.git_hook_script())
        File.chmod!(Path.join(hooks, name), 0o700)
      end

      remote = Path.join(dir, "remote.git")
      work = Path.join(dir, "work")

      env =
        Map.merge(
          %{
            "GIT_AUTHOR_NAME" => "T",
            "GIT_AUTHOR_EMAIL" => "t@example.com",
            "GIT_COMMITTER_NAME" => "T",
            "GIT_COMMITTER_EMAIL" => "t@example.com"
          },
          Copilot.git_hooks_env(hooks, %{})
        )

      git = fn args ->
        System.cmd("git", args, cd: work, env: Enum.to_list(env), stderr_to_stdout: true)
      end

      {_, 0} = System.cmd("git", ["init", "-q", "--bare", "-b", "main", remote])
      {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", work])
      {_, 0} = git.(["remote", "add", "origin", remote])
      {_, 0} = git.(["commit", "-q", "--allow-empty", "-m", "one"])
      {_, 0} = git.(["push", "-q", "origin", "main"])

      %{git: git, work: work, remote: remote}
    end

    defp remote_head(remote) do
      {sha, 0} = System.cmd("git", ["rev-parse", "main"], cd: remote)
      String.trim(sha)
    end

    test "let an ordinary push and a new branch through", %{git: git, remote: remote} do
      {_, 0} = git.(["commit", "-q", "--allow-empty", "-m", "two"])
      assert {_, 0} = git.(["push", "-q", "origin", "main"])
      assert {_, 0} = git.(["push", "-q", "origin", "main:feature"])
      {local, 0} = git.(["rev-parse", "HEAD"])
      assert remote_head(remote) == String.trim(local)
    end

    test "refuse a forced update however it is asked for", %{git: git, remote: remote} do
      {_, 0} = git.(["commit", "-q", "--allow-empty", "-m", "two"])
      {_, 0} = git.(["push", "-q", "origin", "main"])
      before = remote_head(remote)
      {_, 0} = git.(["reset", "-q", "--hard", "HEAD~1"])
      {_, 0} = git.(["commit", "-q", "--allow-empty", "-m", "rewritten"])
      {_, 0} = git.(["config", "alias.shove", "push --force"])
      {_, 0} = git.(["config", "remote.origin.push", "+refs/heads/main:refs/heads/main"])

      for args <- [
            ["push", "--force", "origin", "main"],
            ["push", "origin", "+main"],
            ["push", "--force-with-lease", "origin", "main"],
            ["shove", "origin", "main"],
            ["push", "origin"],
            # Deleting the branch on the remote.
            ["push", "origin", ":main"]
          ] do
        assert {output, status} = git.(args)
        assert status != 0, Enum.join(args, " ")
        assert output =~ "force pushes are switched off", Enum.join(args, " ")
        assert remote_head(remote) == before
      end
    end

    test "refuse a forced update dressed as a fast-forward by a local replace ref or graft",
         %{git: git, remote: remote, work: work} do
      before = remote_head(remote)

      # A commit that does not come after the remote's, which a replace
      # ref here makes look as if it did.
      {_, 0} = git.(["checkout", "-q", "--orphan", "other"])
      {_, 0} = git.(["commit", "-q", "--allow-empty", "-m", "unrelated"])
      {other, 0} = git.(["rev-parse", "HEAD"])
      other = String.trim(other)
      {_, 0} = git.(["replace", "--graft", other, before])
      assert {_, 0} = git.(["merge-base", "--is-ancestor", before, other])

      assert {output, status} = git.(["push", "--force", "origin", "other:main"])
      assert status != 0
      assert output =~ "force pushes are switched off"
      assert remote_head(remote) == before

      # The same with the old graft file.
      {_, 0} = git.(["replace", "-d", other])
      File.mkdir_p!(Path.join([work, ".git", "info"]))
      File.write!(Path.join([work, ".git", "info", "grafts"]), "#{other} #{before}\n")
      assert {output, status} = git.(["push", "--force", "origin", "other:main"])
      assert status != 0
      assert output =~ "force pushes are switched off"
      assert remote_head(remote) == before
    end

    test "refuse replacing a tag or another ref that is not a branch, even with a descendant",
         %{git: git, remote: remote} do
      {_, 0} = git.(["tag", "v1"])
      {_, 0} = git.(["push", "-q", "origin", "v1"])
      {before, 0} = System.cmd("git", ["rev-parse", "refs/tags/v1"], cd: remote)

      # The tag moved to a commit after it, which is a fast-forward of
      # sorts, but git replaces a tag only when forced.
      {_, 0} = git.(["commit", "-q", "--allow-empty", "-m", "two"])
      {_, 0} = git.(["tag", "-f", "v1"])

      for args <- [
            ["push", "--force", "origin", "v1"],
            ["push", "origin", "+refs/tags/v1:refs/tags/v1"]
          ] do
        assert {output, status} = git.(args)
        assert status != 0, Enum.join(args, " ")
        assert output =~ "it would replace refs/tags/v1", Enum.join(args, " ")
        assert System.cmd("git", ["rev-parse", "refs/tags/v1"], cd: remote) == {before, 0}
      end

      # Notes are not a branch either.
      {_, 0} = git.(["notes", "add", "-m", "one", "HEAD~1"])
      {_, 0} = git.(["push", "-q", "origin", "refs/notes/commits"])
      {_, 0} = git.(["notes", "add", "-m", "two", "HEAD"])
      assert {output, status} = git.(["push", "origin", "refs/notes/commits"])
      assert status != 0
      assert output =~ "it would replace refs/notes/commits"

      # A new tag goes through.
      {_, 0} = git.(["tag", "v2"])
      assert {_, 0} = git.(["push", "-q", "origin", "v2"])
    end

    test "run the hooks git finds through an earlier GIT_CONFIG_* setting",
         %{dir: dir, work: work} do
      # The server itself runs with core.hooksPath set this way, ahead of
      # the setting that points git at Joseph's hooks.
      user_hooks = Path.join(dir, "user-hooks")
      File.mkdir_p!(user_hooks)
      File.write!(Path.join(user_hooks, "pre-commit"), "#!/bin/sh\necho user hook ran >&2\n")
      File.chmod!(Path.join(user_hooks, "pre-commit"), 0o755)

      server = %{
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "core.hooksPath",
        "GIT_CONFIG_VALUE_0" => user_hooks
      }

      env =
        Map.merge(
          %{"GIT_AUTHOR_NAME" => "T", "GIT_AUTHOR_EMAIL" => "t@example.com"},
          Copilot.git_hooks_env(Path.join(dir, "git-hooks"), server)
        )
        |> Map.merge(%{"GIT_COMMITTER_NAME" => "T", "GIT_COMMITTER_EMAIL" => "t@example.com"})

      assert {output, 0} =
               System.cmd("git", ["commit", "--allow-empty", "-m", "three"],
                 cd: work,
                 env: Enum.to_list(env),
                 stderr_to_stdout: true
               )

      assert output =~ "user hook ran"
    end

    test "run the repository's own hook as well", %{git: git, work: work} do
      own = Path.join([work, ".git", "hooks", "pre-commit"])
      File.write!(own, "#!/bin/sh\necho own hook ran >&2\nexit 1\n")
      File.chmod!(own, 0o755)

      assert {output, status} = git.(["commit", "--allow-empty", "-m", "three"])
      assert status != 0
      assert output =~ "own hook ran"

      File.write!(own, "#!/bin/sh\nexit 0\n")
      assert {_, 0} = git.(["commit", "-q", "--allow-empty", "-m", "three"])
    end
  end
end
