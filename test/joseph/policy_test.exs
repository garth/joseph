defmodule Joseph.PolicyTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Policy
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Session}
  alias Joseph.Tasks

  setup do
    source =
      Path.join(System.tmp_dir!(), "joseph-test/policy-#{System.unique_integer([:positive])}")

    File.mkdir_p!(source)
    git!(source, ["init", "--quiet", "--initial-branch", "main"])

    git!(source, [
      "-c",
      "user.name=Test",
      "-c",
      "user.email=test@example.com",
      "commit",
      "--quiet",
      "--allow-empty",
      "-m",
      "first"
    ])

    Application.put_env(:joseph, :repos, %{"app" => source})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(source)
      File.rm_rf!(Path.join(Joseph.Paths.get(:workspaces), "app"))
      File.rm_rf!(Joseph.Paths.get(:config))
    end)

    %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp git!(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

  defp write_policy(yaml) do
    File.mkdir_p!(Joseph.Paths.get(:config))
    File.write!(Policy.path(), "---\n#{yaml}\n---\n\n# Guidance\n\nDelegate.\n")
  end

  defp delegate(coordinator, attrs) do
    {:ok, result} = Tasks.delegate(coordinator, Map.put_new(attrs, :brief, "the brief"))
    result
  end

  defp on_branch(branch), do: %{workspace: %{type: "repo", repo: "app", branch: branch}}

  defp decisions(session) do
    for %{type: "policy_decision", payload: payload} <- Sessions.list_events(session.id),
        do: {payload["decision"], payload["rule"]}
  end

  defp status(session), do: Sessions.get_session(session.id).status

  describe "parse/1" do
    test "reads the front matter and the body" do
      text = """
      ---
      delegation:
        default_harness: codex
        reuse: new
        when_busy: ask
        max_concurrent: 2
      workspaces:
        default: scratch
        scratch_ttl: 12h
      interrupts:
        always: [task_failed]
      ---

      # How to coordinate

      Delegate.
      """

      assert {:ok, policy} = Policy.parse(text)

      assert %Policy{
               default_harness: "codex",
               reuse: "new",
               when_busy: "ask",
               max_concurrent: 2,
               scratch_ttl: 43_200,
               body: "# How to coordinate\n\nDelegate."
             } = policy

      assert policy.version =~ ~r/\A[0-9a-f]{12}\z/
    end

    test "uses the defaults for what is left out, and for a file with no front matter" do
      assert {:ok, %Policy{reuse: "per-workspace", when_busy: "queue", max_concurrent: 4}} =
               Policy.parse("---\ndelegation:\n  default_harness: claude-code\n---\n")

      assert {:ok, %Policy{max_concurrent: 4, body: "Just guidance."}} =
               Policy.parse("Just guidance.\n")
    end

    test "names every setting that is wrong" do
      text =
        "---\ndelegation:\n  reuse: sometimes\n  max_concurrent: lots\nworkspaces:\n  scratch_ttl: soon\n---\n"

      assert {:error, {:invalid_policy, [reuse, max, ttl]}} = Policy.parse(text)
      assert reuse =~ "delegation.reuse must be one of new, per-workspace, per-topic"
      assert max =~ "delegation.max_concurrent"
      assert ttl =~ "workspaces.scratch_ttl"

      assert {:error, {:invalid_policy, [_]}} = Policy.parse("---\n: : :\n  - [\n---\n")
    end

    test "reads how a task in a repository ends, which is with a pull request by default" do
      assert {:ok, %Policy{repo_finish: "pull-request"}} = Policy.parse("Just guidance.\n")

      for finish <- ~w(pull-request push none) do
        assert {:ok, %Policy{repo_finish: ^finish}} =
                 Policy.parse("---\nworkspaces:\n  repo_finish: #{finish}\n---\n")
      end

      assert {:error, {:invalid_policy, [problem]}} =
               Policy.parse("---\nworkspaces:\n  repo_finish: merge\n---\n")

      assert problem =~ "workspaces.repo_finish must be one of pull-request, push, none"
    end

    test "the starter template asks for a pull request" do
      assert {:ok, %Policy{repo_finish: "pull-request", body: body}} =
               Policy.parse(File.read!(Policy.template()))

      assert body =~ "# Work on a repository"
    end

    test "reads the default model and effort, and Joseph's own" do
      text = """
      ---
      delegation:
        default_model: sonnet
        default_effort: medium
      coordinator:
        model: opus
        effort: default
      ---
      """

      assert {:ok,
              %Policy{
                default_model: "sonnet",
                default_effort: "medium",
                coordinator_harness: "claude-code",
                coordinator_model: "opus",
                coordinator_effort: nil
              }} = Policy.parse(text)

      assert {:ok, %Policy{default_model: nil, default_effort: nil, coordinator_model: nil}} =
               Policy.parse("Just guidance.\n")
    end

    test "refuses a model or effort its harness does not take" do
      text =
        "---\ndelegation:\n  default_effort: extreme\ncoordinator:\n  model: gpt-9\n---\n"

      assert {:error, {:invalid_policy, [default, coordinator]}} = Policy.parse(text)
      assert default =~ "delegation.default_model and default_effort"
      assert default =~ "no effort level called extreme"
      assert coordinator =~ "coordinator.model and effort"
      assert coordinator =~ "no model called gpt-9"

      assert {:error, {:invalid_policy, [problem]}} =
               Policy.parse("---\ndelegation:\n  default_model: 5\n---\n")

      assert problem =~ "delegation.default_model must be a string"
    end

    test "reads the connectors, and says of a tool whether it reads or changes" do
      write_policy("""
      connectors:
        - server: timesheet_example
          label: Timesheet
          read: [whoami, list_activities]
        - server: tickets-example
      """)

      assert {:ok, %Policy{connectors: [timesheet, tickets]}} = Policy.load()

      assert timesheet == %{
               server: "timesheet_example",
               label: "Timesheet",
               read: ~w(whoami list_activities),
               sources: ~w(user local managed enterprise)
             }

      assert %{server: "tickets-example", label: "tickets-example", read: []} = tickets

      from = %{"name" => "timesheet_example", "source" => "user"}

      assert Policy.connector("mcp__timesheet_example__list_activities", from) ==
               {:read, timesheet}

      assert Policy.connector("mcp__timesheet_example__create_activity", from) ==
               {:change, timesheet}

      # A tool the list has never heard of counts as a change, and so does
      # one that only begins like a tool that reads.
      assert Policy.connector("mcp__timesheet_example__list_activities_and_clear", from) ==
               {:change, timesheet}

      assert Policy.connector("mcp__tickets-example__get_ticket", %{
               "name" => "tickets-example",
               "source" => "local"
             }) == {:change, tickets}

      assert Policy.connector("mcp__timesheet_example_two__whoami", from) == nil
      assert Policy.connector("Bash", nil) == nil
      assert Policy.connector(nil, nil) == nil
    end

    test "is sure of a connector only when the call's server is the one meant" do
      write_policy("""
      connectors:
        - server: claude_ai_Time_Sheet
          read: [whoami]
        - server: tickets
          read: [get_ticket, deep__get_ticket]
          source: plugin
      """)

      whoami = &Policy.connector("mcp__claude_ai_Time_Sheet__whoami", &1)
      ticket = &Policy.connector("mcp__tickets__" <> &1, %{"name" => &2, "source" => &3})

      # The server's name is given as the person sees it.
      assert {:read, _} = whoami.(%{"name" => "claude.ai Time Sheet", "source" => "claudeai"})

      # The same name from the task's repository, another server, or no word
      # of the server at all.
      for origin <- [
            %{"name" => "claude.ai Time Sheet", "source" => "project"},
            %{"name" => "claude_ai_Time_Sheet", "source" => "user"},
            %{"name" => "claude.ai Time", "source" => "claudeai"},
            %{"name" => "claude.ai Time Sheet"},
            %{},
            "claudeai",
            nil
          ] do
        assert {:unsure, %{server: "claude_ai_Time_Sheet"}} = whoami.(origin)
      end

      # `source` in the entry says where the server is from. A server whose
      # name holds `__` is not the one its first part names.
      assert {:read, _} = ticket.("get_ticket", "tickets", "plugin")
      assert {:unsure, _} = ticket.("get_ticket", "tickets", "user")
      assert {:read, _} = ticket.("deep__get_ticket", "tickets", "plugin")
      assert {:unsure, _} = ticket.("deep__get_ticket", "tickets__deep", "plugin")
    end

    test "refuses connectors that a tool's name or a person could not tell apart" do
      for {servers, problem} <- [
            {[{"tickets", "A"}, {"tickets", "B"}], "are the same server"},
            {[{"tickets", "A"}, {"tickets_", "B"}], "are the same server"},
            {[{"tickets__two", "A"}, {"tickets", "B"}], "cannot tell"},
            {[{"tickets", "Desk"}, {"timesheet", "desk "}], "have the same label"}
          ] do
        list = for {server, label} <- servers, do: %{server: server, label: label}

        assert {:error, {:invalid_policy, [message]}} =
                 Policy.parse("---\nconnectors: #{Jason.encode!(list)}\n---\n")

        assert message =~ problem
      end

      assert {:ok, %Policy{connectors: [_, _]}} =
               Policy.parse("---\nconnectors: [{server: tickets}, {server: tickets_two}]\n---\n")
    end

    test "tells a list with no connectors from a file that says nothing of them" do
      assert {:ok, %Policy{connectors: [], connectors_given?: true}} =
               Policy.parse("---\nconnectors: []\n---\n")

      for text <- ["", "# Guidance", "---\nconnectors:\n---\n", "---\nconnectors: []\n"] do
        assert {:ok, %Policy{connectors: [], connectors_given?: false}} = Policy.parse(text)
      end
    end

    test "has no connectors unless the file names some, and none when it cannot be read" do
      assert {:ok, %Policy{connectors: []}} = Policy.parse("# Guidance")
      assert Policy.connector("mcp__timesheet_example__create_activity", nil) == nil

      write_policy("delegation:\n  reuse: sometimes")
      assert Policy.connector("mcp__timesheet_example__create_activity", nil) == nil
    end

    test "refuses connectors that could never match a tool" do
      for {yaml, problem} <- [
            {"connectors: timesheet", "connectors must be a list"},
            {"connectors:\n  - label: Timesheet", "each entry needs a server"},
            {"connectors:\n  - server: Time sheet", "letters, digits, _ and - only"},
            {"connectors:\n  - server: timesheet\n    label: 5", "label of timesheet"},
            {"connectors:\n  - server: timesheet\n    read: whoami", "read of timesheet"},
            {"connectors:\n  - server: timesheet\n    source: [user]", "source of timesheet"}
          ] do
        assert {:error, {:invalid_policy, [message]}} = Policy.parse("---\n#{yaml}\n---\n")
        assert message =~ problem
      end
    end

    test "the starter template is a valid policy" do
      assert {:ok, %Policy{max_concurrent: 4, body: "# How to coordinate" <> _}} = Policy.load()
    end
  end

  describe "load_own/0, for a decision that protects something" do
    setup do
      repos = Application.get_env(:joseph, :repos)
      Application.put_env(:joseph, :repos, %{"app" => "/srv/app"})

      on_exit(fn ->
        if repos,
          do: Application.put_env(:joseph, :repos, repos),
          else: Application.delete_env(:joseph, :repos)
      end)
    end

    # A section somebody began, or whose lines lost their indent.
    @emptied [
      {"sandbox:", "sandbox must be a mapping"},
      {"sandbox: ~", "sandbox must be a mapping"},
      {"sandbox:\n  default:", "sandbox.default must be on or off"},
      {"sandbox:\n  workspaces:", "sandbox.workspaces must be a mapping"},
      {"sandbox:\n  workspaces:\n    repo:", "sandbox.workspaces.repo must be on or off"},
      {"sandbox:\n  repos:", "sandbox.repos must be a mapping"},
      {"sandbox:\n  repos:\n    app:", "sandbox.repos.app must be on or off"},
      {"sandbox:\n  folders:", "sandbox.folders must be a mapping"},
      {"sandbox:\n  no_push:", "sandbox.no_push must be a list"}
    ]

    defp own(yaml) do
      Joseph.SandboxHelpers.write_policy(yaml)
      Policy.load_own()
    end

    test "reads a file with one meaning" do
      yaml =
        "sandbox:\n  default: on\n  repos:\n    app: off\n  no_push: [app]\n" <>
          "  folders:\n    all: [/opt/tools]\n    app: [/opt/app]\n"

      assert {:ok, %Policy{sandbox: %{default: :on, repos: %{"app" => :off}}}} = own(yaml)
    end

    test "reads nothing that could have been meant another way" do
      for {yaml, problem} <- [
            {"sandbox:\n  default: on\nsandbox:\n  default: off", ~s("sandbox" is there twice)},
            {"sandbox:\n  default: on\n  default: off", ~s("default" is there twice)},
            {"sandbox:\n  repos:\n    app: on\n    app: off", ~s("app" is there twice)},
            {"sandbox:\n  folders:\n    all:\n      - path: /a\n        path: /b",
             ~s("path" is there twice)},
            {"sandbox:\n  default: on\n...\n--- {limits: {}}", "more than one document"},
            {"sandbx:\n  default: on", ~s("sandbx" is not a section)},
            {"sandbox:\n  default: off\nSandbox:\n  default: on", ~s("Sandbox" is not a section)},
            {"sandbox:\n  defualt: on", ~s(defualt)},
            {"sandbox:\n  repos:\n    ap: on", ~s(sandbox.repos names "ap")},
            {"sandbox:\n  no_push: [ap]", ~s(sandbox.no_push names "ap")},
            {"sandbox:\n  folders:\n    al: [/opt]", ~s(sandbox.folders names "al")}
          ] do
        assert {:error, {:invalid_policy, [message]}} = own(yaml), yaml
        assert message =~ problem
      end
    end

    test "refuses a sandbox section, or a key in it, with nothing under it" do
      for {yaml, problem} <- @emptied do
        assert {:error, {:invalid_policy, [message]}} = own(yaml), yaml
        assert message =~ problem
      end
    end

    test "which a server with no sandbox reads as not there" do
      for {yaml, _problem} <- @emptied do
        Joseph.SandboxHelpers.write_policy(yaml)
        assert {:ok, %Policy{sandbox: sandbox}} = Policy.load(), yaml
        assert sandbox == %Policy{}.sandbox
        assert Joseph.Sandbox.wanted("repo", "app") == {:ok, :off, "sandbox.default=off"}
      end
    end
  end

  describe "the sandbox section" do
    defp sandbox(yaml) do
      {:ok, policy} = Policy.parse("---\n#{yaml}\n---\n")
      policy
    end

    test "is off for every task when the policy says nothing" do
      {:ok, policy} = Policy.parse("Just guidance.\n")

      for {type, repo} <- [{"repo", "app"}, {"scratch", nil}, {"named", nil}, {"none", nil}] do
        assert Policy.sandboxed?(policy, type, repo) == {:off, "sandbox.default=off"}
      end
    end

    test "a repository's entry decides before its workspace type, and that before the default" do
      policy =
        sandbox("""
        sandbox:
          default: off
          workspaces:
            repo: on
            scratch: on
          repos:
            app: on
            other: off
        """)

      assert Policy.sandboxed?(policy, "repo", "app") == {:on, "sandbox.repos.app=on"}
      assert Policy.sandboxed?(policy, "repo", "other") == {:off, "sandbox.repos.other=off"}
      assert Policy.sandboxed?(policy, "repo", "third") == {:on, "sandbox.workspaces.repo=on"}
      assert Policy.sandboxed?(policy, "scratch", nil) == {:on, "sandbox.workspaces.scratch=on"}
      assert Policy.sandboxed?(policy, "none", nil) == {:off, "sandbox.default=off"}
      # A repository's entry is for its worktrees alone.
      assert Policy.sandboxed?(policy, "scratch", "app") == {:on, "sandbox.workspaces.scratch=on"}
    end

    test "takes true and false for on and off" do
      policy = sandbox("sandbox:\n  default: true\n  workspaces:\n    none: false\n")
      assert Policy.sandboxed?(policy, "scratch", nil) == {:on, "sandbox.default=on"}
      assert Policy.sandboxed?(policy, "none", nil) == {:off, "sandbox.workspaces.none=off"}
    end

    test "refuses a slip, which must not read as off" do
      for {yaml, problem} <- [
            {"sandbox: on", "sandbox must be a mapping"},
            {"sandbox:\n  default: yes please", "sandbox.default must be on or off"},
            {"sandbox:\n  default: record", "sandbox.default must be on or off"},
            {"sandbox:\n  defualt: on", "sandbox does not take \"defualt\""},
            {"sandbox:\n  workspaces:\n    repos: on",
             "sandbox.workspaces does not take \"repos\""},
            {"sandbox:\n  repos:\n    app: enforce", "sandbox.repos.app must be on or off"},
            {"sandbox:\n  repos: on", "sandbox.repos must be a mapping"},
            {"sandbox:\n  folders:\n    app: /opt/tools", "sandbox.folders.app must be a list"},
            {"sandbox:\n  folders:\n    app:\n      - tools", "sandbox.folders.app"},
            {"sandbox:\n  folders:\n    app:\n      - /opt/../home", "sandbox.folders.app"},
            {"sandbox:\n  folders:\n    app:\n      - path: /opt/tools\n        write: perhaps",
             "sandbox.folders.app"},
            {"sandbox:\n  folders:\n    app:\n      - path: /opt/tools\n        mode: rw",
             "sandbox.folders.app"},
            {"sandbox:\n  no_push: app", "sandbox.no_push must be a list"},
            {"sandbox:\n  no_push:\n    - 3", "sandbox.no_push must be a list"}
          ] do
        assert {:error, {:invalid_policy, problems}} = Policy.parse("---\n#{yaml}\n---\n")
        assert Enum.any?(problems, &(&1 =~ problem)), inspect(problems)
      end
    end

    test "names the folders a sandboxed task is given, for all and for its repository" do
      policy =
        sandbox("""
        sandbox:
          folders:
            all:
              - /opt/tools
            app:
              - path: /var/cache/app
                write: true
              - path: /opt/sdk
        """)

      assert Policy.sandbox_folders(policy, nil) == [{"/opt/tools", :read}]
      assert Policy.sandbox_folders(policy, "other") == [{"/opt/tools", :read}]

      assert Policy.sandbox_folders(policy, "app") ==
               [{"/opt/tools", :read}, {"/var/cache/app", :write}, {"/opt/sdk", :read}]

      assert Policy.sandbox_folders(sandbox("sandbox:\n  default: on\n"), "app") == []
    end

    test "names the repositories whose branches the server does not push" do
      policy = sandbox("sandbox:\n  no_push:\n    - app\n")
      refute Policy.push?(policy, "app")
      assert Policy.push?(policy, "other")
      assert Policy.push?(sandbox("sandbox:\n  default: on\n"), "app")
    end
  end

  describe "a new task" do
    test "starts, records its decision and the policy version", %{coordinator: coordinator} do
      {:ok, policy} = Policy.load()

      assert %{task: task, decision: "started", rule: "workspace is free"} =
               delegate(coordinator, %{})

      assert %Session{status: "running", harness: "claude-code"} = task
      assert task.config_version == policy.version
      assert decisions(task) == [{"started", "workspace is free"}]
    end

    test "takes its harness and scratch ttl from the policy", %{coordinator: coordinator} do
      write_policy("delegation:\n  default_harness: codex\nworkspaces:\n  scratch_ttl: 2h")
      assert {:error, {:unknown_harness, "codex"}} = Tasks.delegate(coordinator, %{brief: "a"})

      %{task: task} = delegate(coordinator, %{harness: "claude-code"})
      assert Joseph.Workspaces.get(task.workspace_id).ttl == 7_200
    end

    test "takes its model and effort from the policy unless the request names them",
         %{coordinator: coordinator} do
      write_policy("delegation:\n  default_model: sonnet\n  default_effort: medium")

      assert %{task: %Session{model: "sonnet", effort: "medium"}} = delegate(coordinator, %{})

      assert %{task: %Session{model: "opus", effort: "medium"}} =
               delegate(coordinator, %{model: "opus"})

      # The word default asks for the harness's own choice, not the policy's.
      assert %{task: %Session{model: "sonnet", effort: nil}} =
               delegate(coordinator, %{effort: "default"})
    end

    test "keeps the policy's model and effort for its default harness",
         %{coordinator: coordinator} do
      harnesses = Application.fetch_env!(:joseph, :harnesses)
      Application.put_env(:joseph, :harnesses, Map.put(harnesses, "other", Joseph.Harness.Fake))
      on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)

      write_policy("delegation:\n  default_model: sonnet\n  default_effort: medium")

      assert %{task: %Session{harness: "other", model: nil, effort: nil}} =
               delegate(coordinator, %{harness: "other"})
    end

    test "is refused while the policy file is not valid", %{coordinator: coordinator} do
      write_policy("delegation:\n  when_busy: panic")

      assert {:error, {:invalid_policy, [problem]}} = Tasks.delegate(coordinator, %{brief: "a"})
      assert problem =~ "delegation.when_busy"
      assert Tasks.list_tasks() == []
    end
  end

  describe "max_concurrent" do
    test "holds a task back until another has finished its turn", %{coordinator: coordinator} do
      write_policy("delegation:\n  max_concurrent: 2")

      %{task: first} = delegate(coordinator, %{name: "one"})
      %{task: _second} = delegate(coordinator, %{name: "two"})

      assert %{task: third, decision: "queued", rule: "delegation.max_concurrent=2"} =
               delegate(coordinator, %{name: "three"})

      assert third.status == "queued"
      assert [%Input{state: "queued"}] = Sessions.list_inputs(third.id)
      assert decisions(third) == [{"queued", "delegation.max_concurrent=2"}]

      :ok = Sessions.signal(first.id, "turn_ended")
      :ok = Tasks.Dispatcher.dispatch()

      assert status(third) == "running"
      assert [%Input{state: "delivered"}] = Sessions.list_inputs(third.id)
    end

    test "starts waiting tasks by priority, then age", %{coordinator: coordinator} do
      write_policy("delegation:\n  max_concurrent: 1")

      %{task: first} = delegate(coordinator, %{})
      %{task: low} = delegate(coordinator, %{})
      %{task: high} = delegate(coordinator, %{priority: 5})

      {:ok, _} = Tasks.complete_task(first, %{outcome: "done"})
      :ok = Tasks.Dispatcher.dispatch()

      assert status(high) == "running"
      assert status(low) == "queued"
    end

    test "0 means no limit", %{coordinator: coordinator} do
      write_policy("delegation:\n  max_concurrent: 0")

      for _ <- 1..6 do
        assert %{decision: "started"} = delegate(coordinator, %{})
      end
    end
  end

  describe "reuse and when_busy" do
    test "per-workspace sends the request to the session in that workspace",
         %{coordinator: coordinator} do
      %{task: first} = delegate(coordinator, on_branch("one"))
      :ok = Sessions.signal(first.id, "turn_ended")

      assert %{task: joined, decision: "joined", rule: "delegation.reuse=per-workspace"} =
               delegate(coordinator, Map.put(on_branch("one"), :brief, "and this"))

      assert joined.id == first.id
      assert [_, %Input{body: "and this", state: "delivered"}] = Sessions.list_inputs(first.id)
      assert {"joined", "delegation.reuse=per-workspace"} in decisions(first)
      assert length(Tasks.list_tasks()) == 1
    end

    test "a request that names the settings of the session there joins it",
         %{coordinator: coordinator} do
      %{task: first} = delegate(coordinator, Map.merge(on_branch("one"), %{model: "opus"}))

      assert %{task: joined, decision: "joined"} =
               delegate(
                 coordinator,
                 Map.merge(on_branch("one"), %{harness: "claude-code", model: "opus"})
               )

      assert joined.id == first.id
    end

    test "a request that names other settings than the session there is turned back",
         %{coordinator: coordinator} do
      %{task: first} = delegate(coordinator, Map.merge(on_branch("one"), %{model: "opus"}))

      assert %{task: there, decision: "ask", rule: rule} =
               delegate(
                 coordinator,
                 Map.merge(on_branch("one"), %{model: "haiku", effort: "low", brief: "and this"})
               )

      assert rule == "the session there has another model and effort"
      assert %Session{model: "opus", effort: nil} = there
      assert there.id == first.id
      assert [%Input{}] = Sessions.list_inputs(first.id)
      assert length(Tasks.list_tasks()) == 1
      assert decisions(coordinator) == [{"ask", rule}]

      # Asking for the harness's own choice differs from a session given a model.
      assert %{decision: "ask", rule: "the session there has another model"} =
               delegate(coordinator, Map.merge(on_branch("one"), %{model: "default"}))
    end

    test "the policy's defaults never keep a request from joining", %{coordinator: coordinator} do
      %{task: first} = delegate(coordinator, Map.merge(on_branch("one"), %{model: "opus"}))
      write_policy("delegation:\n  default_model: sonnet")

      assert %{task: joined, decision: "joined"} = delegate(coordinator, on_branch("one"))
      assert joined.id == first.id
    end

    test "when_busy: queue puts the request behind the current turn",
         %{coordinator: coordinator} do
      %{task: first} = delegate(coordinator, on_branch("one"))

      assert %{task: joined, decision: "joined", rule: "delegation.when_busy=queue"} =
               delegate(coordinator, Map.put(on_branch("one"), :brief, "and this"))

      assert joined.id == first.id
      assert [_, %Input{body: "and this", state: "queued"}] = Sessions.list_inputs(first.id)
    end

    test "when_busy: new-session makes a session that waits for the workspace",
         %{coordinator: coordinator} do
      write_policy("delegation:\n  when_busy: new-session")
      %{task: first} = delegate(coordinator, on_branch("one"))

      assert %{task: second, decision: "queued", rule: "delegation.when_busy=new-session"} =
               delegate(coordinator, on_branch("one"))

      assert second.id != first.id
      assert second.workspace_id == first.workspace_id
      assert second.status == "queued"

      # An idle session still holds the worktree.
      :ok = Sessions.signal(first.id, "turn_ended")
      :ok = Tasks.Dispatcher.dispatch()
      assert status(second) == "queued"

      {:ok, _} = Tasks.complete_task(first, %{outcome: "done"})
      :ok = Tasks.Dispatcher.dispatch()
      assert status(second) == "running"
    end

    test "when_busy: ask does nothing and says so", %{coordinator: coordinator} do
      write_policy("delegation:\n  when_busy: ask")
      %{task: first} = delegate(coordinator, on_branch("one"))

      assert %{task: busy, decision: "ask", rule: "delegation.when_busy=ask"} =
               delegate(coordinator, on_branch("one"))

      assert busy.id == first.id
      assert [%Input{}] = Sessions.list_inputs(first.id)
      assert length(Tasks.list_tasks()) == 1
      assert decisions(coordinator) == [{"ask", "delegation.when_busy=ask"}]

      assert {:error, {:ask_user, id}} =
               Tasks.start_task(coordinator, Map.put(on_branch("one"), :brief, "b"))

      assert id == first.id
    end

    test "reuse: new never joins, and a second session waits for the worktree",
         %{coordinator: coordinator} do
      write_policy("delegation:\n  reuse: new")
      %{task: first} = delegate(coordinator, on_branch("one"))
      :ok = Sessions.signal(first.id, "turn_ended")

      assert %{task: second, decision: "queued", rule: "delegation.reuse=new"} =
               delegate(coordinator, on_branch("one"))

      assert second.id != first.id

      assert %{decision: "started"} = delegate(coordinator, on_branch("two"))
    end

    test "scratch tasks never share", %{coordinator: coordinator} do
      %{task: first} = delegate(coordinator, %{})
      %{task: second, decision: "started"} = delegate(coordinator, %{})

      assert first.workspace_id != second.workspace_id
    end
  end
end
