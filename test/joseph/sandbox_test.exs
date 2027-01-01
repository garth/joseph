defmodule Joseph.SandboxTest do
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SandboxHelpers
  import Joseph.SessionHelpers

  alias Joseph.Harness
  alias Joseph.Harness.Fake
  alias Joseph.Sandbox
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Git.Dirs

  # Tests that make a sandbox need bubblewrap, and a machine that lets it
  # make one.
  @usable usable?()

  setup do
    on_exit(fn -> Application.delete_env(:joseph, Fake) end)
    :ok
  end

  defp task(type \\ "scratch") do
    {:ok, workspace} = Workspaces.create(%{type: type})
    on_exit(fn -> if workspace.path, do: File.rm_rf!(workspace.path) end)
    create_session(%{workspace_id: workspace.id})
  end

  defp repository do
    source = Path.join(System.tmp_dir!(), "joseph-test/sb-#{System.unique_integer([:positive])}")
    File.mkdir_p!(source)
    git!(source, ["init", "--quiet", "--initial-branch", "main"])

    git!(
      source,
      ~w(-c user.name=Test -c user.email=test@example.com commit --quiet) ++
        ["--allow-empty", "-m", "first"]
    )

    Application.put_env(:joseph, :repos, %{"app" => source, "elsewhere" => source <> "-other"})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(source)
      File.rm_rf!(Path.join(Joseph.Paths.get(:workspaces), "app"))
    end)

    source
  end

  defp git!(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

  # A task on `branch` of the repository `app`, as a sandboxed one is
  # given it: in a repository of its own, which the server makes with git
  # confined.
  defp own_repository(branch) do
    jail = Application.get_env(:joseph, :git_jail)
    Application.put_env(:joseph, :git_jail, bwrap())

    on_exit(fn ->
      if jail,
        do: Application.put_env(:joseph, :git_jail, jail),
        else: Application.delete_env(:joseph, :git_jail)
    end)

    {:ok, workspace} =
      Workspaces.create(%{type: "repo", repo: "app", branch: branch}, sandbox: true)

    create_session(%{workspace_id: workspace.id})
  end

  # A program that answers as `nix store info --json` would, with `script`.
  defp stand_in_nix(script) do
    path = Path.join(System.tmp_dir!(), "joseph-test/nix-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n#{script}\n")
    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm(path) end)
    path
  end

  describe "decide/1" do
    test "no task is sandboxed until the policy says so" do
      assert {:ok, :off, "sandbox.default=off"} = Sandbox.decide(task())
      set_up()
      write_policy("sandbox:\n  default: off")
      assert {:ok, :off, "sandbox.default=off"} = Sandbox.decide(task())
    end

    test "follows the policy for the task's workspace" do
      write_policy("sandbox:\n  default: off\n  workspaces:\n    scratch: on\n")
      assert {:ok, :on, "sandbox.workspaces.scratch=on"} = Sandbox.decide(task("scratch"))
      assert {:ok, :off, "sandbox.default=off"} = Sandbox.decide(task("none"))
    end

    test "follows the policy's entry for the task's repository" do
      repository()
      write_policy("sandbox:\n  repos:\n    app: on\n")
      {:ok, workspace} = Workspaces.create(%{type: "repo", repo: "app", branch: "task-a"})
      session = create_session(%{workspace_id: workspace.id})
      assert {:ok, :on, "sandbox.repos.app=on"} = Sandbox.decide(session)
      assert {:ok, :off, _} = Sandbox.decide(task("scratch"))
    end

    test "Joseph's own agent is never sandboxed" do
      write_policy("sandbox:\n  default: on\n")
      joseph = create_session(%{kind: "coordinator", name: "coordinator"})
      assert {:ok, :off, _} = Sandbox.decide(joseph)
    end

    test "a session that started in the sandbox stays in it, whatever the policy says now" do
      session = %{task() | sandbox: true}
      assert {:ok, :on, _} = Sandbox.decide(session)
    end

    test "a policy that cannot be read starts nothing where a sandbox is set up" do
      write_policy("sandbox:\n  default: perhaps\n")
      task = task()

      assert capture_log(fn ->
               assert {:ok, :off, "sandbox.default=off"} = Sandbox.decide(task)
             end) =~ "sandbox.default must be on or off"

      set_up(command: "/somewhere/bwrap")
      assert {:error, {:policy_unreadable, [problem]}} = Sandbox.decide(task)
      assert problem =~ "sandbox.default must be on or off"
    end
  end

  describe "check/2, for a task that has to be sandboxed" do
    test "says that no sandbox is set up" do
      assert Sandbox.check(task(), Fake) == {:error, :not_set_up}
    end

    test "says that the harness cannot run in one" do
      set_up(command: "/somewhere/bwrap")
      session = task()
      assert Sandbox.check(session, Fake) == {:error, {:harness, session.harness}}
      refute Harness.sandbox?(Joseph.Harness.Bare)
    end

    test "says that bubblewrap cannot make one" do
      Fake.sandbox(true)

      for command <- ["/somewhere/bwrap", System.find_executable("false")] do
        set_up(command: command)
        assert Sandbox.check(task(), Fake) == {:error, :unusable}
      end
    end

    test "says that a task on the default branch's own checkout cannot be" do
      source = repository()
      Fake.sandbox(true)
      set_up(command: System.find_executable("true"))

      workspace =
        Repo.insert!(%Workspaces.Workspace{
          type: "repo",
          repo: "app",
          lane: "direct",
          path: source
        })

      session = create_session(%{workspace_id: workspace.id})
      assert Sandbox.check(session, Fake) == {:error, :direct_lane}
    end

    @tag skip: !@usable && "bubblewrap cannot make a sandbox here"
    test "passes where one can be made" do
      Fake.sandbox(true)
      set_up()
      assert Sandbox.check(task(), Fake) == :ok
    end
  end

  describe "explain/1" do
    test "says in plain words why, and that nothing was started" do
      for reason <- [
            :not_set_up,
            :unusable,
            {:harness, "codex"},
            :direct_lane,
            {:policy_unreadable, ["sandbox must be a mapping, not nil"]},
            :no_claude_login,
            :claude_settings,
            {:opencode_login_unusable, ["invented"]},
            :old_systemd,
            {:folder, "/opt/tools"},
            :no_socket,
            {:home, :eacces},
            {:workspace, "it is not a git checkout"},
            {:folder_through, "/opt/tools/inner"},
            {:needs_through, "/opt/login"},
            :sandboxes_shared,
            :something_else
          ] do
        text = Sandbox.explain(reason)
        assert String.starts_with?(text, "This task has to run in the sandbox, and ")
        assert String.ends_with?(text, ". Nothing was started.")
        refute text =~ "{" or text =~ ":e", text
      end

      assert Sandbox.explain({:harness, "codex"}) =~ "codex"
      assert Sandbox.explain({:folder_through, "/opt/tools/inner"}) =~ "/opt/tools/inner"
      assert Sandbox.explain(:sandboxes_shared) =~ "JOSEPH_SANDBOXES_DIR"
    end
  end

  describe "plan/2" do
    setup do
      set_up(command: "/somewhere/bwrap")
      write_policy("sandbox:\n  default: off")
    end

    test "gives the task a home of its own where the user's is, and its own folders" do
      session = task()
      context = Harness.context(session)
      assert {:ok, %Sandbox{} = sandbox} = Sandbox.plan(session, context)

      assert sandbox.command == "/somewhere/bwrap"
      assert sandbox.home == Sandbox.home(session.id)
      assert File.stat!(sandbox.home).mode |> Bitwise.band(0o777) == 0o700

      writable = pairs(sandbox.args, "--bind")
      readable = pairs(sandbox.args, "--ro-bind")

      assert {sandbox.home, System.user_home!()} in writable
      assert {context.cwd, context.cwd} in writable
      assert {Joseph.Files.dir(session.id), Joseph.Files.dir(session.id)} in writable
      assert {context.runtime_dir, context.runtime_dir} in readable

      tasks = Path.dirname(Joseph.MCP.tasks_socket_path())
      assert {tasks, tasks} in readable

      # Nothing of the server's or of another task's is a source.
      for {from, _to} <- writable ++ readable do
        refute from == System.user_home!()
        refute from == Joseph.Paths.get(:sandboxes)
        refute from == Joseph.Paths.get(:scratch)
        refute from == Joseph.Paths.get(:files)
        refute from == Joseph.Attachments.root()
      end

      assert sandbox.env["HOME"] == System.user_home!()
      assert "PATH" in sandbox.pass
      refute Enum.any?(sandbox.pass, &Joseph.ServerEnv.own?/1)
    end

    @tag skip: !@usable && "bubblewrap cannot make a sandbox here"
    test "gives the folders the policy names, to read unless it says otherwise" do
      [tools, cache, other] =
        for name <- ~w(tools cache other) do
          dir =
            Path.join(
              System.tmp_dir!(),
              "joseph-test/#{name}-#{System.unique_integer([:positive])}"
            )

          File.mkdir_p!(dir)
          on_exit(fn -> File.rm_rf!(dir) end)
          dir
        end

      source = repository()

      write_policy("""
      sandbox:
        folders:
          all:
            - #{tools}
          app:
            - path: #{cache}
              write: true
          elsewhere:
            - #{other}
      """)

      session = own_repository("task-f")
      {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))
      assert {tools, tools} in pairs(sandbox.args, "--ro-bind")
      assert {cache, cache} in pairs(sandbox.args, "--bind")
      refute Enum.any?(sandbox.args, &(&1 == other))
      assert File.dir?(source)

      # A task outside that repository has the folders for all and no more.
      session = task()
      {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))
      assert {tools, tools} in pairs(sandbox.args, "--ro-bind")
      refute Enum.any?(sandbox.args, &(&1 == cache))
    end

    test "starts nothing for a folder that is missing, or that would show the user's files or other tasks" do
      session = task()

      for folder <- [
            "/nowhere/at/all",
            System.user_home!(),
            Path.dirname(System.user_home!()),
            "/",
            Joseph.Paths.get(:sandboxes),
            Path.dirname(Joseph.Paths.get(:sandboxes)),
            Path.join(Joseph.Paths.get(:sandboxes), session.id)
          ] do
        write_policy("sandbox:\n  folders:\n    all:\n      - #{folder}\n")
        assert Sandbox.plan(session, Harness.context(session)) == {:error, {:folder, folder}}
      end
    end

    test "judges a folder by where it is, with the links in its path followed" do
      session = task()

      base =
        Path.join(System.tmp_dir!(), "joseph-test/links-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(base, "tools"))
      on_exit(fn -> File.rm_rf!(base) end)

      for {name, target} <- [
            {"home", System.user_home!()},
            {"above", Path.dirname(System.user_home!())},
            {"files", Joseph.Paths.get(:files)},
            {"homes", Joseph.Paths.get(:sandboxes)}
          ] do
        link = Path.join(base, name)
        File.ln_s!(target, link)
        write_policy("sandbox:\n  folders:\n    all:\n      - #{link}\n")
        assert Sandbox.plan(session, Harness.context(session)) == {:error, {:folder, link}}

        # And so is a path that goes through the link.
        through = Path.join(link, ".")
        write_policy("sandbox:\n  folders:\n    all:\n      - #{through}\n")
        assert Sandbox.plan(session, Harness.context(session)) == {:error, {:folder, through}}
      end

      # A link to a folder a task may have: the folder that was judged is
      # what is mounted, at the link's path, so a link that leads
      # elsewhere by the time the agent starts changes nothing.
      link = Path.join(base, "linked-tools")
      File.ln_s!(Path.join(base, "tools"), link)
      write_policy("sandbox:\n  folders:\n    all:\n      - #{link}\n")
      {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))
      sources = for {from, _to} <- pairs(sandbox.args, "--ro-bind"), do: from
      assert {Dirs.real(Path.join(base, "tools")), link} in pairs(sandbox.args, "--ro-bind")
      refute link in sources

      # The same for a folder the task may write to.
      write_policy("sandbox:\n  folders:\n    all:\n      - path: #{link}\n        write: true\n")
      {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))
      assert {Dirs.real(Path.join(base, "tools")), link} in pairs(sandbox.args, "--bind")
    end

    test "starts nothing for a folder that is reached through one tasks write to" do
      session = task()
      other = task()

      base =
        Path.join(System.tmp_dir!(), "joseph-test/through-#{System.unique_integer([:positive])}")

      shared = Path.join(base, "shared")
      tools = Path.join(base, "tools")
      for dir <- [Path.join(shared, "inner"), tools], do: File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(base) end)

      # A link in the shared folder that leads out of it, a link beside
      # it that leads into it, and one that gets out by way of the first.
      File.ln_s!(tools, Path.join(shared, "out"))
      File.ln_s!(Path.join(shared, "inner"), Path.join(base, "in"))
      File.ln_s!(Path.join(shared, "out"), Path.join(base, "hop"))

      policy = fn section, folder ->
        between = if section == "all", do: "", else: "    all:\n"

        write_policy(
          "sandbox:\n  folders:\n    #{section}:\n" <>
            "      - path: #{shared}\n        write: true\n" <>
            between <> "      - #{folder}\n"
        )
      end

      Application.put_env(:joseph, :repos, %{"elsewhere" => Path.join(base, "elsewhere")})
      on_exit(fn -> Application.delete_env(:joseph, :repos) end)

      # Whichever tasks the policy lets write to the shared folder.
      for section <- ["all", "elsewhere"],
          folder <- [
            Path.join(shared, "inner"),
            Path.join(shared, "out"),
            Path.join(base, "in"),
            Path.join(base, "hop")
          ] do
        policy.(section, folder)

        assert Sandbox.plan(session, Harness.context(session)) ==
                 {:error, {:folder_through, folder}}
      end

      # A folder beside the shared one is given, and so is the shared one.
      policy.("all", tools)
      assert {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))
      assert {Dirs.real(tools), tools} in pairs(sandbox.args, "--ro-bind")
      assert {Dirs.real(shared), shared} in pairs(sandbox.args, "--bind")

      # A folder in another task's workspace is in a folder a task writes
      # to as well.
      folder = Path.join(Workspaces.get(other.workspace_id).path, "inner")
      File.mkdir_p!(folder)
      write_policy("sandbox:\n  folders:\n    all:\n      - #{folder}\n")

      assert Sandbox.plan(session, Harness.context(session)) ==
               {:error, {:folder_through, folder}}
    end

    test "a folder that changed after it was judged stops the start" do
      session = task()

      base =
        Path.join(System.tmp_dir!(), "joseph-test/swapped-#{System.unique_integer([:positive])}")

      {shared, other} = {Path.join(base, "shared"), Path.join(base, "other")}
      for dir <- [shared, other], do: File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(base) end)
      write_policy("sandbox:\n  folders:\n    all:\n      - #{shared}\n")
      assert {:ok, _} = Sandbox.plan(session, Harness.context(session))

      for swap <- [fn -> File.ln_s!(other, shared) end, fn -> :gone end] do
        File.rm_rf!(shared)
        File.mkdir_p!(shared)

        Process.put({Sandbox, :before_pins}, fn ->
          File.rm_rf!(shared)
          swap.()
        end)

        assert Sandbox.plan(session, Harness.context(session)) == {:error, :folders_changed}
      end
    end

    test "a folder a running task was given still counts when the policy gives it no more" do
      {first, second} = {task(), task()}

      base =
        Path.join(System.tmp_dir!(), "joseph-test/held-#{System.unique_integer([:positive])}")

      {shared, tools} = {Path.join(base, "shared"), Path.join(base, "tools")}
      for dir <- [shared, tools], do: File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(base) end)

      write_policy(
        "sandbox:\n  folders:\n    all:\n      - path: #{shared}\n        write: true\n"
      )

      assert {:ok, sandbox} = Sandbox.plan(first, Harness.context(first))
      assert {Dirs.real(shared), shared} in pairs(sandbox.args, "--bind")

      # The user takes the folder away, and gives one that is reached
      # through it, by a link the first task can change.
      link = Path.join(shared, "link")
      File.ln_s!(tools, link)
      write_policy("sandbox:\n  folders:\n    all:\n      - #{link}\n")

      for session <- [first, second] do
        assert Sandbox.plan(session, Harness.context(session)) ==
                 {:error, {:folder_through, link}}
      end

      # The same for a folder the harness writes to, and for a file of the
      # user's it reads.
      write_policy("sandbox:\n  default: off")

      for needs <- [%{write: [link]}, %{read: [link]}] do
        assert Sandbox.plan(second, Harness.context(second), needs) ==
                 {:error, {:needs_through, link}}
      end

      # A record that cannot be read is not taken for an empty one.
      record = Path.join(Path.dirname(Sandbox.home(first.id)), "written")
      kept = File.read!(record)
      File.write!(record, "[")

      assert capture_log(fn ->
               assert {:error, {:home, _}} = Sandbox.plan(second, Harness.context(second))
             end) =~ "could not be read"

      File.write!(record, kept)

      # Once the task is archived and its agent has gone, it is over.
      first |> Ecto.Changeset.change(archived_at: DateTime.utc_now()) |> Repo.update!()
      write_policy("sandbox:\n  folders:\n    all:\n      - #{link}\n")
      assert {:ok, sandbox} = Sandbox.plan(second, Harness.context(second))
      assert {Dirs.real(tools), link} in pairs(sandbox.args, "--ro-bind")
    end

    test "gives no folder reached through a task's files or what the harness writes to" do
      session = task()
      base = Path.join(System.tmp_dir!(), "joseph-test/own-#{System.unique_integer([:positive])}")
      {login, tools} = {Path.join(base, "login"), Path.join(base, "tools")}
      files = Joseph.Files.dir(session.id)
      for dir <- [login, tools, files], do: File.mkdir_p!(dir)
      on_exit(fn -> for dir <- [base, files], do: File.rm_rf!(dir) end)

      for folder <- [login, files], link = Path.join(folder, "link") do
        File.ln_s!(tools, link)
        write_policy("sandbox:\n  folders:\n    all:\n      - #{link}\n")

        assert Sandbox.plan(session, Harness.context(session), %{write: [login]}) ==
                 {:error, {:folder_through, link}}
      end
    end

    test "starts nothing where the sandboxes' homes are not apart from what the task writes to" do
      session = task()
      context = Harness.context(session)
      paths = Application.get_env(:joseph, :paths)
      on_exit(fn -> Application.put_env(:joseph, :paths, paths) end)

      homes = fn dir ->
        File.mkdir_p!(dir)
        on_exit(fn -> File.rm_rf!(dir) end)
        Application.put_env(:joseph, :paths, Keyword.put(paths, :sandboxes, dir))
      end

      # Inside the task's workspace, the task would have every home.
      homes.(Path.join(context.cwd, "homes"))
      assert Sandbox.plan(session, context) == {:error, :sandboxes_shared}

      # Around it, the workspace would be among the homes.
      around = Path.dirname(context.cwd)
      Application.put_env(:joseph, :paths, Keyword.put(paths, :sandboxes, around))
      on_exit(fn -> File.rm_rf!(Path.join(around, session.id)) end)
      assert Sandbox.plan(session, context) == {:error, :sandboxes_shared}

      # A folder the harness writes to counts too, and so does a link.
      apart =
        Path.join(System.tmp_dir!(), "joseph-test/apart-#{System.unique_integer([:positive])}")

      homes.(Path.join(apart, "login/homes"))
      File.ln_s!(Path.join(apart, "login"), Path.join(apart, "link"))

      for folder <- [Path.join(apart, "login"), Path.join(apart, "link")] do
        assert Sandbox.plan(session, context, %{write: [folder]}) == {:error, :sandboxes_shared}
      end

      on_exit(fn -> File.rm_rf!(apart) end)

      # Beside all of them it starts.
      homes.(Path.join(apart, "homes"))

      assert {:ok, _sandbox} =
               Sandbox.plan(session, context, %{write: [Path.join(apart, "login")]})
    end

    test "starts nothing for a folder that is, holds or lies in one of the server's own" do
      session = task()
      other = task()

      login =
        Path.join(System.tmp_dir!(), "joseph-test/login-#{System.unique_integer([:positive])}")

      database = Path.dirname(Application.get_env(:joseph, Joseph.Repo)[:database])

      for folder <- [login, Path.join(login, "inside"), Joseph.Files.dir(other.id)] do
        File.mkdir_p!(folder)
        on_exit(fn -> File.rm_rf!(folder) end)
      end

      for key <- ~w(runtime files uploads config vault)a, do: File.mkdir_p!(Joseph.Paths.get(key))

      refused =
        for(
          key <- ~w(runtime files uploads config vault workspaces scratch)a,
          do: Joseph.Paths.get(key)
        ) ++
          [
            Joseph.Files.dir(other.id),
            database,
            Path.dirname(database),
            login,
            Path.join(login, "inside"),
            Path.dirname(login)
          ]

      for folder <- refused, write <- [false, true] do
        write_policy("""
        sandbox:
          folders:
            all:
              - path: #{folder}
                write: #{write}
        """)

        assert Sandbox.plan(session, Harness.context(session), %{write: [login]}) ==
                 {:error, {:folder, folder}}
      end

      # Another task's workspace is the policy's to give.
      folder = Joseph.Workspaces.get(other.workspace_id).path
      write_policy("sandbox:\n  folders:\n    all:\n      - #{folder}\n")
      assert {:ok, sandbox} = Sandbox.plan(session, Harness.context(session), %{write: [login]})
      assert {folder, folder} in pairs(sandbox.args, "--ro-bind")
    end

    test "starts nothing for a policy's folder that would show another harness's sign-in" do
      session = task()
      dir = Path.join(System.tmp_dir!(), "joseph-test/kept-#{System.unique_integer([:positive])}")
      logins = for name <- ~w(claude codex), do: Path.join(dir, "logins/#{name}")
      files = for name <- ~w(claude copilot opencode), do: Path.join(dir, "#{name}/token")
      for path <- [Path.join(dir, "free") | logins], do: File.mkdir_p!(path)

      for file <- files do
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, "an invented token")
      end

      settings = Application.get_env(:joseph, Sandbox)
      keys = ~w(claude_token_file copilot_token_file opencode_auth_file)a
      Application.put_env(:joseph, Sandbox, Enum.zip(keys, files) ++ settings)

      for {key, login} <- Enum.zip(~w(claude_login_dir codex_login_dir)a, logins) do
        Application.put_env(:joseph, key, login)
        on_exit(fn -> Application.delete_env(:joseph, key) end)
      end

      on_exit(fn -> File.rm_rf!(dir) end)

      for folder <- logins ++ Enum.map(files, &Path.dirname/1) ++ [Path.join(dir, "logins"), dir] do
        write_policy("sandbox:\n  folders:\n    all:\n      - #{folder}\n")

        assert Sandbox.plan(session, Harness.context(session), %{}) ==
                 {:error, {:folder, folder}}
      end

      write_policy("sandbox:\n  folders:\n    all:\n      - #{dir}/free\n")
      assert {:ok, _sandbox} = Sandbox.plan(session, Harness.context(session), %{})
    end

    test "starts nothing with a sign-in in what the harness is given, by a link or not" do
      session = task()
      dir = Path.join(System.tmp_dir!(), "joseph-test/held-#{System.unique_integer([:positive])}")
      [login, apart, read] = for name <- ~w(login apart read), do: Path.join(dir, name)
      for path <- [login, apart, Path.join(read, "deep")], do: File.mkdir_p!(path)
      on_exit(fn -> File.rm_rf!(dir) end)
      settings = Application.get_env(:joseph, Sandbox)
      write_policy("sandbox:\n  default: on\n")

      plan = fn key, file, needs ->
        Application.put_env(:joseph, Sandbox, [{key, file} | settings])
        Sandbox.plan(session, Harness.context(session), needs)
      end

      token = fn path ->
        File.write!(path, "an invented token")
        path
      end

      in_login = token.(Path.join(login, "token"))
      in_read = token.(Path.join(read, "deep/token"))
      free = token.(Path.join(apart, "token"))

      # A link outside that leads in, one inside that leads out, and a
      # folder that is a link.
      File.ln_s!(in_login, Path.join(apart, "leads-in"))
      File.ln_s!(free, Path.join(login, "leads-out"))
      File.ln_s!(login, Path.join(apart, "folder"))
      File.ln_s!(free, Path.join(read, "leads-out"))
      workspace = Path.join(Harness.context(session).cwd, "token")

      for {key, words} <- [
            claude_token_file: "Claude Code's token",
            copilot_token_file: "Copilot's token",
            opencode_auth_file: "OpenCode's sign-in"
          ] do
        for file <- [
              in_login,
              Path.join(apart, "leads-in"),
              Path.join(login, "leads-out"),
              Path.join(apart, "folder/token"),
              # One that is not there yet could be made there.
              Path.join(login, "none")
            ] do
          reason = {:holds_sign_in, login, key}
          assert plan.(key, file, %{write: [login]}) == {:error, reason}
          assert Sandbox.explain(reason) =~ "#{login}, which the task would be given, holds"
          assert Sandbox.explain(reason) =~ words
          assert Sandbox.explain(reason) =~ "Nothing was started."
        end

        assert plan.(key, in_read, %{read: [read]}) == {:error, {:holds_sign_in, read, key}}

        assert plan.(key, token.(workspace), %{}) ==
                 {:error, {:holds_sign_in, Path.dirname(workspace), key}}

        # Apart from all that the task has it is no matter, and neither is a
        # link to it in a folder the task can only read.
        for file <- [free, Path.join(read, "leads-out")],
            do: assert({:ok, _} = plan.(key, file, %{write: [login], read: [read]}))
      end
    end

    test "starts nothing with a sign-in in any mount there is, the system's in /etc included" do
      session = task()
      settings = Application.get_env(:joseph, Sandbox)
      write_policy("sandbox:\n  default: on\n")
      on_exit(fn -> for key <- [:claude_login_dir, :codex_login_dir], do: put_login(key, nil) end)
      plan = fn needs -> Sandbox.plan(session, Harness.context(session), needs) end

      assert {:ok, sandbox} = plan.(%{})
      options = ~w(--bind --ro-bind --ro-bind-try)
      sources = for option <- options, {from, _to} <- pairs(sandbox.args, option), do: from
      assert "/etc/passwd" in sources
      assert Sandbox.home(session.id) in sources

      # Only the names of the files count here. None of them is read, and a
      # name that nothing has yet stands for a file made there later.
      for from <- sources, file <- [from, Path.join(from, "an-invented-sign-in")] do
        for key <- [:claude_token_file, :copilot_token_file, :opencode_auth_file] do
          Application.put_env(:joseph, Sandbox, [{key, file} | settings])
          assert {:error, {:holds_sign_in, _path, ^key}} = plan.(%{})
        end

        Application.put_env(:joseph, Sandbox, settings)

        for key <- [:claude_login_dir, :codex_login_dir] do
          put_login(key, file)
          assert {:error, {:holds_sign_in, _path, ^key} = reason} = plan.(%{})
          assert Sandbox.explain(reason) =~ "the folder of C"
          put_login(key, nil)
        end
      end
    end

    test "gives a harness its own sign-in's folder, and not the other's" do
      session = task()
      dir = Path.join(System.tmp_dir!(), "joseph-test/own-#{System.unique_integer([:positive])}")
      [claude, codex] = for name <- ~w(claude codex), do: Path.join(dir, name)
      for path <- [claude, codex], do: File.mkdir_p!(path)
      write_policy("sandbox:\n  default: on\n")
      put_login(:claude_login_dir, claude)
      put_login(:codex_login_dir, codex)

      on_exit(fn ->
        for key <- [:claude_login_dir, :codex_login_dir], do: put_login(key, nil)
        File.rm_rf!(dir)
      end)

      plan = fn needs -> Sandbox.plan(session, Harness.context(session), needs) end
      assert {:ok, _sandbox} = plan.(%{write: [claude]})
      assert {:ok, _sandbox} = plan.(%{write: [codex]})

      assert plan.(%{write: [claude], read: [codex]}) ==
               {:error, {:holds_sign_in, codex, :codex_login_dir}}

      assert plan.(%{write: [codex], read: [dir]}) ==
               {:error, {:holds_sign_in, dir, :claude_login_dir}}
    end

    test "gives nothing from inside another harness's sign-in, by any name" do
      session = task()
      dir = Path.join(System.tmp_dir!(), "joseph-test/in-#{System.unique_integer([:positive])}")
      [claude, codex, apart] = for name <- ~w(claude codex apart), do: Path.join(dir, name)
      for path <- [claude, Path.join(codex, "deep"), apart], do: File.mkdir_p!(path)
      auth = Path.join(codex, "auth.json")
      File.write!(auth, ~s({"invented": true}))
      token = Path.join(apart, "token")
      File.write!(token, "an invented token")
      File.ln_s!(codex, Path.join(apart, "to-codex"))
      File.ln_s!(auth, Path.join(apart, "to-auth"))
      File.ln_s!(token, Path.join(apart, "to-token"))
      File.ln!(token, Path.join(apart, "same-token"))
      File.ln!(auth, Path.join(apart, "same-auth"))
      write_policy("sandbox:\n  default: on\n")
      put_login(:claude_login_dir, claude)
      put_login(:codex_login_dir, codex)
      settings = Application.get_env(:joseph, Sandbox)

      on_exit(fn ->
        for key <- [:claude_login_dir, :codex_login_dir], do: put_login(key, nil)
        Application.put_env(:joseph, Sandbox, settings)
        File.rm_rf!(dir)
      end)

      plan = fn needs -> Sandbox.plan(session, Harness.context(session), needs) end

      # A folder or a file inside the other harness's, or a link or a
      # second name that leads there.
      for mode <- [:read, :write],
          from <- [
            auth,
            Path.join(codex, "deep"),
            Path.join(apart, "to-codex/deep"),
            Path.join(apart, "to-auth"),
            Path.join(apart, "same-auth")
          ] do
        needs = %{write: [claude]} |> Map.update(mode, [from], &(&1 ++ [from]))
        assert {:error, {:holds_sign_in, ^from, :codex_login_dir}} = plan.(needs)
      end

      # The same for a file that holds a token.
      Application.put_env(:joseph, Sandbox, [{:claude_token_file, token} | settings])

      for mode <- [:read, :write],
          from <- [Path.join(apart, "to-token"), Path.join(apart, "same-token")] do
        assert {:error, {:holds_sign_in, ^from, :claude_token_file}} = plan.(%{mode => [from]})
      end

      # A harness still gets its own folder, and what is apart from both.
      Application.put_env(:joseph, Sandbox, settings)
      assert {:ok, _sandbox} = plan.(%{write: [codex], read: [Path.join(apart, "to-token")]})

      assert {:ok, _sandbox} =
               plan.(%{write: [claude], read: [token, Path.join(apart, "to-token")]})
    end

    defp put_login(key, nil), do: Application.delete_env(:joseph, key)
    defp put_login(key, dir), do: Application.put_env(:joseph, key, dir)

    test "gives the server's own files read-only, in a folder that stays where it is" do
      session = task()
      home = Path.join(System.tmp_dir!(), "joseph-test/own-#{System.unique_integer([:positive])}")
      File.mkdir_p!(home)
      on_exit(fn -> File.rm_rf!(home) end)
      settings = Application.get_env(:joseph, Sandbox)
      Application.put_env(:joseph, Sandbox, [{:user_home, home} | settings])
      files = [{"invented.json", "invented text", Path.join(home, ".agent/settings.json")}]

      plan = fn -> Sandbox.plan(session, Harness.context(session), %{files: files}) end
      assert {:ok, sandbox} = plan.()

      # The text is in a file beside the task's home, which it cannot reach.
      theirs = Sandbox.home(session.id)
      file = Path.join(Path.dirname(theirs), "invented.json")
      assert File.read!(file) == "invented text"
      assert {file, Path.join(home, ".agent/settings.json")} in pairs(sandbox.args, "--ro-bind")

      # A mount point cannot be moved, so the folder is one, and what is
      # there is compared with what the server saw.
      folder = Path.join(theirs, ".agent")
      assert {folder, Path.join(home, ".agent")} in pairs(sandbox.args, "--bind")
      assert List.keymember?(sandbox.pins, Path.join(home, ".agent"), 0)

      for change <- [&File.ln_s!(home, &1), &File.write!(&1, "in the way")] do
        File.rm_rf!(folder)
        change.(folder)
        assert plan.() == {:error, :home_changed}
      end
    end

    test "gives git a few of the user's settings and none of the user's files" do
      session = task()

      home =
        Path.join(System.tmp_dir!(), "joseph-test/home-#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(home, ".config/git"))
      on_exit(fn -> File.rm_rf!(home) end)
      set_up(user_home: home)
      at = Path.join(home, ".gitconfig")

      # With no settings of the user's there is nothing to give.
      {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))
      refute Enum.any?(pairs(sandbox.args, "--ro-bind"), fn {_from, to} -> to == at end)

      File.write!(Path.join(home, ".config/git/config"), """
      [user]
      \tname = Earlier Name
      \temail = task@example.com
      [credential]
      \thelper = store
      [core]
      \tsshCommand = ssh -i /an/invented/key
      \tautocrlf = input
      """)

      File.write!(at, """
      [user]
      \tname = A \\"Quoted\\" Task \\\\ Co
      [include]
      \tpath = #{Path.join(home, "more")}
      [http]
      \textraHeader = Authorization: Bearer an-invented-secret
      [url "https://user:an-invented-secret@example.com/"]
      \tinsteadOf = https://example.com/
      [remote "origin"]
      \turl = https://user:an-invented-secret@example.com/app.git
      """)

      File.write!(Path.join(home, "more"), "[pull]\n\trebase = true\n")

      {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))
      file = Path.join([Joseph.Paths.get(:sandboxes), session.id, "gitconfig"])
      assert {file, at} in pairs(sandbox.args, "--ro-bind")
      refute Enum.any?(sandbox.args, &(&1 == Path.join(home, ".config/git/config")))
      refute String.starts_with?(file, Sandbox.home(session.id))
      refute File.read!(file) =~ "invented"

      {listing, 0} = System.cmd("git", ["config", "--file", file, "--list"])

      assert listing |> String.split("\n", trim: true) |> Enum.sort() == [
               "core.autocrlf=input",
               "pull.rebase=true",
               "user.email=task@example.com",
               ~S(user.name=A "Quoted" Task \ Co)
             ]
    end

    test "mounts what the harness needs, to read or to write" do
      session = task()

      login =
        Path.join(System.tmp_dir!(), "joseph-test/needs-#{System.unique_integer([:positive])}")

      File.mkdir_p!(login)
      on_exit(fn -> File.rm_rf!(login) end)
      needs = %{read: ["/etc/ssl"], write: [login]}
      {:ok, sandbox} = Sandbox.plan(session, Harness.context(session), needs)
      assert {"/etc/ssl", "/etc/ssl"} in pairs(sandbox.args, "--ro-bind")
      assert {login, login} in pairs(sandbox.args, "--bind")
    end

    test "gives the Nix daemon's socket only when the daemon does not trust the user" do
      socket = "/nix/var/nix/daemon-socket"
      session = task()

      there? = File.exists?(Path.join(socket, "socket"))
      store = "unix://#{socket}/socket"

      answers = %{
        ~s({"trusted":false,"url":"daemon","version":"2.35.6"}) => there?,
        # Nix names the store by its address when the socket is not
        # where it looks by default.
        ~s({"trusted":false,"url":"#{store}"}) => there?,
        ~s({"trusted":true,"url":"daemon"}) => false,
        ~s({"url":"daemon"}) => false,
        # An answer from another store says nothing of this daemon.
        ~s({"trusted":false,"url":"dummy://"}) => false,
        ~s({"trusted":false,"url":"unix:///elsewhere/socket"}) => false,
        ~s({"trusted":false,"url":"ssh-ng://builder"}) => false,
        ~s({"trusted":false}) => false,
        ~s([{"trusted":false,"url":"daemon"}]) => false,
        "not json" => false
      }

      for {answer, given?} <- answers do
        set_up(command: "/somewhere/bwrap", nix: stand_in_nix("printf '%s\\n' '#{answer}'"))
        {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))
        assert {socket, socket} in pairs(sandbox.args, "--ro-bind") == given?, answer
        assert sandbox.env["NIX_REMOTE"] == "daemon" == given?, answer
      end

      good = ~s({"trusted":false,"url":"daemon"})

      # A warning beside the answer is passed over.
      warned = "echo 'warning: ignoring a setting' >&2; printf '%s\\n' '#{good}'"
      set_up(command: "/somewhere/bwrap", nix: stand_in_nix(warned))
      assert Sandbox.nix_socket() == if(there?, do: [socket], else: [])

      # An answer with an error is no answer.
      set_up(command: "/somewhere/bwrap", nix: stand_in_nix("printf '%s\\n' '#{good}'; exit 1"))
      assert Sandbox.nix_socket() == []
      set_up(command: "/somewhere/bwrap", nix: stand_in_nix("exit 1"))
      assert Sandbox.nix_socket() == []
      set_up(command: "/somewhere/bwrap", nix: "/nowhere/nix")
      assert Sandbox.nix_socket() == []
    end

    test "asks the daemon behind the socket, whatever store is the default" do
      socket = "/nix/var/nix/daemon-socket"

      asked =
        Path.join(System.tmp_dir!(), "joseph-test/asked-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm(asked) end)

      # The stand-in answers as the daemon does only when it is asked for
      # the store at the socket, and as a store that trusts everyone
      # otherwise.
      script = """
      printf '%s\\n' "$@" > #{asked}
      store=
      while [ $# -gt 0 ]; do
        if [ "$1" = --store ]; then store=$2; fi
        shift
      done
      if [ "$store" = unix://#{socket}/socket ]; then
        printf '%s\\n' '{"trusted":false,"url":"daemon"}'
      else
        printf '%s\\n' '{"trusted":true,"url":"dummy://"}'
      fi
      """

      set_up(command: "/somewhere/bwrap", nix: stand_in_nix(script))

      if File.exists?(Path.join(socket, "socket")) do
        assert Sandbox.nix_socket() == [socket]
        args = asked |> File.read!() |> String.split("\n", trim: true)

        assert ["store", "info", "--json", "--store", "unix://#{socket}/socket"] ==
                 Enum.take(args, -5)
      else
        # With no daemon on the machine nothing is asked.
        assert Sandbox.nix_socket() == []
        refute File.exists?(asked)
      end
    end

    @tag skip: !@usable && "bubblewrap cannot make a sandbox here"
    test "a task on a repository is given its own repository and nothing of the listed one" do
      source = repository()
      session = own_repository("task-b")
      workspace = Workspaces.get(session.workspace_id)
      assert workspace.copy
      {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))

      writable = pairs(sandbox.args, "--bind")
      readable = pairs(sandbox.args, "--ro-bind")
      assert {workspace.path, workspace.path} in writable

      # The repository is whole in the task's folder: its git folder is a
      # folder there, with objects of its own and no word of another's.
      assert File.dir?(Path.join(workspace.path, ".git"))
      refute File.exists?(Path.join(workspace.path, ".git/objects/info/alternates"))
      refute File.read!(Path.join(workspace.path, ".git/config")) =~ source

      # Nothing of the listed checkout is given, to write to or to read.
      for {from, _to} <- writable ++ readable do
        refute from == source
        refute String.starts_with?(from, source <> "/")
      end

      refute Enum.any?(sandbox.args, &(is_binary(&1) and String.contains?(&1, source)))
    end

    test "a worktree, which shares the listed repository's git folder, is not sandboxed" do
      repository()
      {:ok, workspace} = Workspaces.create(%{type: "repo", repo: "app", branch: "task-c"})
      refute workspace.copy
      session = create_session(%{workspace_id: workspace.id})

      assert Sandbox.plan(session, Harness.context(session)) == {:error, :shared_worktree}
      assert Sandbox.explain(:shared_worktree) =~ "Nothing was started."
    end

    test "passes on only the settings on the list from those the server's environment gives git" do
      names = ~w(GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1
         GIT_CONFIG_VALUE_1 GIT_CONFIG_KEY_2 GIT_CONFIG_VALUE_2 GIT_CONFIG_KEY_3
         GIT_CONFIG_VALUE_3)

      before = Map.new(names, &{&1, System.get_env(&1)})

      on_exit(fn ->
        for {name, value} <- before do
          if value, do: System.put_env(name, value), else: System.delete_env(name)
        end
      end)

      System.put_env(%{
        "GIT_CONFIG_COUNT" => "4",
        "GIT_CONFIG_KEY_0" => "http.extraHeader",
        "GIT_CONFIG_VALUE_0" => "Authorization: Bearer an-invented-secret",
        "GIT_CONFIG_KEY_1" => "user.name",
        "GIT_CONFIG_VALUE_1" => "A Task",
        "GIT_CONFIG_KEY_2" => "credential.helper",
        "GIT_CONFIG_VALUE_2" => "store --file /an/invented/file",
        "GIT_CONFIG_KEY_3" => "url.https://user:an-invented-secret@example.com/.insteadOf",
        "GIT_CONFIG_VALUE_3" => "https://example.com/"
      })

      session = task()
      {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))

      assert sandbox.env["GIT_CONFIG_COUNT"] == "1"
      assert sandbox.env["GIT_CONFIG_KEY_0"] == "user.name"
      assert sandbox.env["GIT_CONFIG_VALUE_0"] == "A Task"
      refute Enum.any?(sandbox.env, fn {_name, value} -> value =~ "invented" end)
      refute Enum.any?(sandbox.pass, &String.starts_with?(&1, "GIT_CONFIG"))
    end
  end

  describe "attach/2 and remove/1" do
    test "puts a task's attachments in a folder of its own, and removes it with the home" do
      set_up(command: "/somewhere/bwrap")
      write_policy("sandbox:\n  default: off")
      session = task()
      folder = Path.join(Joseph.Attachments.root(), Ecto.UUID.generate())
      File.mkdir_p!(folder)
      File.write!(Path.join(folder, "notes.txt"), "an invented note")
      File.ln_s!("/etc/hostname", Path.join(folder, "link"))
      on_exit(fn -> File.rm_rf!(folder) end)

      assert {:ok, dir} = Sandbox.attach(session.id, [folder, folder <> "-gone"])

      assert File.read!(Path.join([dir, Path.basename(folder), "notes.txt"])) ==
               "an invented note"

      # Only plain files are given.
      refute File.exists?(Path.join([dir, Path.basename(folder), "link"]))
      assert {:ok, ^dir} = Sandbox.attach(session.id, [folder])

      {:ok, sandbox} = Sandbox.plan(session, Harness.context(session))
      assert {dir, Joseph.Attachments.root()} in pairs(sandbox.args, "--ro-bind")

      assert Sandbox.remove(session.id) == :ok
      refute File.exists?(Path.dirname(dir))
      # The attachment itself is the server's and stays.
      assert File.exists?(Path.join(folder, "notes.txt"))
    end

    @tag :capture_log
    test "a file that cannot be looked at is an error, and is not passed over" do
      session = task()
      folder = Path.join(Joseph.Attachments.root(), Ecto.UUID.generate())
      File.mkdir_p!(folder)
      File.write!(Path.join(folder, "notes.txt"), "an invented note")

      on_exit(fn ->
        File.chmod(folder, 0o700)
        File.rm_rf!(folder)
      end)

      # Its name can be read and nothing else of it.
      File.chmod!(folder, 0o400)
      assert Sandbox.attach(session.id, [folder]) == {:error, {:home, :eacces}}

      File.chmod!(folder, 0o700)
      assert {:ok, dir} = Sandbox.attach(session.id, [folder])
      assert File.exists?(Path.join([dir, Path.basename(folder), "notes.txt"]))
    end
  end
end
