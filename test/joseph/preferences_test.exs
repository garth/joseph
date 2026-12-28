defmodule Joseph.PreferencesTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Coordinator
  alias Joseph.Harness
  alias Joseph.Policy
  alias Joseph.Preferences
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    :ok
  end

  defp write_policy(yaml) do
    File.mkdir_p!(Joseph.Paths.get(:config))
    File.write!(Policy.path(), "---\n#{yaml}\n---\n")
  end

  @configured """
  delegation:
    default_model: sonnet
    default_effort: low
  coordinator:
    model: opus
    effort: high
  """

  describe "put/2 and get/1" do
    test "nothing is chosen to begin with" do
      assert Preferences.get(:coordinator) == %{model: nil, effort: nil}
      assert Preferences.get(:tasks) == %{model: nil, effort: nil}
    end

    test "a choice is kept, changed and cleared, each kind of agent apart" do
      assert {:ok, %{model: "opus", effort: "max"}} =
               Preferences.put(:coordinator, %{model: " opus ", effort: "max"})

      assert {:ok, _} = Preferences.put(:tasks, %{model: "claude-sonnet-5-5", effort: nil})

      assert Preferences.get(:coordinator) == %{model: "opus", effort: "max"}
      assert Preferences.get(:tasks) == %{model: "claude-sonnet-5-5", effort: nil}

      assert {:ok, _} = Preferences.put(:coordinator, %{model: "haiku", effort: "default"})
      assert Preferences.get(:coordinator) == %{model: "haiku", effort: nil}

      assert {:ok, _} = Preferences.put(:coordinator, %{model: "", effort: nil})
      assert Preferences.get(:coordinator) == %{model: nil, effort: nil}
      assert Preferences.get(:tasks) == %{model: "claude-sonnet-5-5", effort: nil}
    end

    test "a value the harness does not take is refused with the choices, and nothing is saved" do
      {:ok, _} = Preferences.put(:tasks, %{model: "opus", effort: "high"})

      assert {:error, {:unsupported, :model, "claude-code", "gpt-9", _} = refusal} =
               Preferences.put(:tasks, %{model: "gpt-9", effort: "low"})

      assert Harness.refusal(refusal) =~ "Models: fable, opus, sonnet, haiku"

      assert {:error, {:unsupported, :effort, "claude-code", "extreme", _} = refusal} =
               Preferences.put(:tasks, %{model: "sonnet", effort: "extreme"})

      assert Harness.refusal(refusal) =~ "Effort levels: low, medium, high, xhigh, max."
      assert Preferences.get(:tasks) == %{model: "opus", effort: "high"}
    end

    test "nothing is saved while the policy cannot be read" do
      write_policy("delegation:\n  when_busy: panic")
      assert {:error, {:invalid_policy, _}} = Preferences.put(:tasks, %{model: "opus"})
      assert Preferences.get(:tasks) == %{model: nil, effort: nil}
    end
  end

  describe "policy/0" do
    test "is the policy from AGENTS.md when nothing is chosen" do
      write_policy(@configured)
      assert {:ok, policy} = Preferences.policy()
      assert {:ok, ^policy} = Policy.load()
    end

    test "puts a choice before AGENTS.md, one setting at a time" do
      write_policy(@configured)
      {:ok, _} = Preferences.put(:tasks, %{model: "haiku", effort: nil})
      {:ok, _} = Preferences.put(:coordinator, %{model: nil, effort: "max"})

      assert {:ok,
              %Policy{
                default_model: "haiku",
                default_effort: "low",
                coordinator_model: "opus",
                coordinator_effort: "max"
              }} = Preferences.policy()
    end

    test "keeps a choice with its harness, so another harness does not get it" do
      {:ok, _} = Preferences.put(:tasks, %{model: "opus", effort: "high"})
      {:ok, _} = Preferences.put(:coordinator, %{model: "opus", effort: "high"})

      # The harness is changed to one that takes neither.
      harnesses = Application.get_env(:joseph, :harnesses)
      Application.put_env(:joseph, :harnesses, Map.put(harnesses, "bare", Joseph.Harness.Bare))
      on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)
      write_policy("delegation:\n  default_harness: bare")

      assert {:ok, %Policy{default_model: nil, default_effort: nil, coordinator_model: nil}} =
               Preferences.policy()

      assert {:ok, %{harness: "bare", chosen: %{model: nil, effort: nil}, ignored: []}} =
               Preferences.describe(:tasks)

      # Back on Claude Code, the choice is there again.
      write_policy("delegation:\n  default_harness: claude-code")

      assert {:ok, %Policy{default_model: "opus", coordinator_model: "opus"}} =
               Preferences.policy()
    end

    test "passes over a choice the harness no longer takes" do
      {:ok, _} = Preferences.put(:tasks, %{model: "opus", effort: "high"})

      config = Application.get_env(:joseph, Joseph.Harness.Fake, [])
      Application.put_env(:joseph, Joseph.Harness.Fake, Keyword.put(config, :models, ~w(haiku)))
      on_exit(fn -> Application.put_env(:joseph, Joseph.Harness.Fake, config) end)

      assert {:ok, %Policy{default_model: nil, default_effort: "high"}} = Preferences.policy()
      assert {:ok, %{ignored: [:model]}} = Preferences.describe(:tasks)
    end
  end

  describe "connectors/0" do
    @listed "connectors:\n  - server: timesheet_example\n    read: [whoami]"

    test "are the policy's, and none on a server that has never had any" do
      assert Preferences.connectors() == {:ok, []}

      write_policy(@listed)

      assert {:ok, [%{server: "timesheet_example", read: ["whoami"]}]} =
               Preferences.connectors()
    end

    test "a policy that cannot be read is none where the last good one had none" do
      write_policy("workspaces:\n  git_mode: branch")
      assert Preferences.connectors() == {:ok, []}

      write_policy("connectors: timesheet_example")
      assert Preferences.connectors() == {:ok, []}
    end

    test "a policy that cannot be read is an error where the last good one had some" do
      write_policy(@listed)
      assert {:ok, [_connector]} = Preferences.connectors()

      write_policy("connectors: timesheet_example")
      assert {:error, {:invalid_policy, [problem]}} = Preferences.connectors()
      assert problem =~ "connectors must be a list"

      # An empty list is how a policy says that it has none any more, and
      # that is remembered too.
      write_policy("connectors: []")
      assert Preferences.connectors() == {:ok, []}
      write_policy("connectors: timesheet_example")
      assert Preferences.connectors() == {:ok, []}
    end

    test "a policy that has lost its list is an error where the last good one had some" do
      write_policy(@listed)
      assert {:ok, [_connector]} = Preferences.connectors()
      path = Joseph.Policy.path()

      lost = fn ->
        assert {:error, {:invalid_policy, [problem]}} = Preferences.connectors()
        problem
      end

      # The file is gone, and then comes back broken.
      File.rm!(path)
      assert lost.() =~ "connectors: []"
      write_policy("connectors: timesheet_example")
      assert lost.() =~ "connectors must be a list"

      for text <- ["", "# Guidance", "---\n#{@listed}\n", "---\nconnectors:\n---\n"] do
        File.write!(path, text)
        assert lost.() =~ "says nothing of them"
      end

      write_policy(@listed)
      assert {:ok, [_connector]} = Preferences.connectors()
    end

    test "are in the context a task's agent is launched with" do
      write_policy(@listed)
      session = create_session(%{harness: "claude-code"})
      assert {:ok, [%{server: "timesheet_example"}]} = Harness.context(session).connectors
    end
  end

  describe "describe/1" do
    test "gives the harness's options, the choice and what AGENTS.md says" do
      write_policy(@configured)
      {:ok, _} = Preferences.put(:coordinator, %{model: "fable", effort: nil})

      assert {:ok, about} = Preferences.describe(:coordinator)
      assert about.harness == "claude-code"
      assert about.options.models == ~w(fable opus sonnet haiku)
      assert about.options.efforts == ~w(low medium high xhigh max)
      assert about.chosen == %{model: "fable", effort: nil}
      assert about.configured == %{model: "opus", effort: "high"}
      assert about.ignored == []

      assert {:ok, %{configured: %{model: "sonnet", effort: "low"}}} =
               Preferences.describe(:tasks)
    end
  end

  describe "a task" do
    setup do
      %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
    end

    test "is launched with the chosen defaults when it names nothing", %{coordinator: coordinator} do
      {:ok, _} = Preferences.put(:tasks, %{model: "haiku", effort: "medium"})

      assert {:ok, %Session{model: "haiku", effort: "medium"}} =
               Tasks.start_task(coordinator, %{brief: "a"})
    end

    test "takes what it names, then the choice, then AGENTS.md, then the harness",
         %{coordinator: coordinator} do
      # Nothing anywhere: the harness chooses.
      assert {:ok, %Session{model: nil, effort: nil}} =
               Tasks.start_task(coordinator, %{brief: "a"})

      # AGENTS.md alone.
      write_policy(@configured)

      assert {:ok, %Session{model: "sonnet", effort: "low"}} =
               Tasks.start_task(coordinator, %{brief: "b"})

      # A choice for the model comes before AGENTS.md. The effort, not
      # chosen, still comes from AGENTS.md.
      {:ok, _} = Preferences.put(:tasks, %{model: "haiku", effort: nil})

      assert {:ok, %Session{model: "haiku", effort: "low"}} =
               Tasks.start_task(coordinator, %{brief: "c"})

      # What the request names comes before both.
      assert {:ok, %Session{model: "opus", effort: "low"}} =
               Tasks.start_task(coordinator, %{brief: "d", model: "opus"})

      assert {:ok, %Session{model: "fable", effort: "max"}} =
               Tasks.start_task(coordinator, %{brief: "e", model: "fable", effort: "max"})

      # A request that says default asks for the harness's own choice.
      assert {:ok, %Session{model: nil, effort: "low"}} =
               Tasks.start_task(coordinator, %{brief: "f", model: "default"})
    end

    # The two ways to give one task something else both end in a request
    # that names it: the user asks Joseph for it, or a rule in the text of
    # AGENTS.md tells Joseph to. Neither is overridden by the settings page.
    test "takes the model and effort start_task names, whatever settings and AGENTS.md say",
         %{coordinator: coordinator} do
      write_policy(@configured)
      {:ok, _} = Preferences.put(:tasks, %{model: "haiku", effort: "medium"})

      assert {:ok, %Session{model: "opus", effort: "high"}} =
               Tasks.start_task(coordinator, %{brief: "a", model: "opus", effort: "high"})

      # The next one, which names nothing, is back on the settings page's choice.
      assert {:ok, %Session{model: "haiku", effort: "medium"}} =
               Tasks.start_task(coordinator, %{brief: "b"})
    end

    test "that is already running keeps what it was launched with", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      {:ok, _} = Preferences.put(:tasks, %{model: "opus", effort: "high"})

      assert %Session{model: nil, effort: nil} = Joseph.Sessions.get_session(task.id)
    end

    test "is still refused a value the harness does not take", %{coordinator: coordinator} do
      {:ok, _} = Preferences.put(:tasks, %{model: "haiku", effort: "medium"})

      assert {:error, {:unsupported, :model, "claude-code", "gpt-9", _}} =
               Tasks.start_task(coordinator, %{brief: "a", model: "gpt-9"})
    end
  end

  describe "a second harness" do
    setup do
      harnesses = Application.get_env(:joseph, :harnesses)
      Application.put_env(:joseph, :harnesses, Map.put(harnesses, "second", Joseph.Harness.Fake))
      on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)
      %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
    end

    test "keeps its own model and effort, which its tasks get", %{coordinator: coordinator} do
      write_policy(@configured)
      {:ok, _} = Preferences.put(:tasks, %{harness: "second", model: "opus", effort: "high"})

      # Chosen as the default harness, it does not get AGENTS.md's model,
      # which belongs to claude-code.
      assert {:ok, %Policy{default_harness: "second", default_model: "opus"}} =
               Preferences.policy()

      assert {:ok, %{harness: "second", configured_harness: "claude-code"}} =
               Preferences.describe(:tasks)

      # Back to the harness AGENTS.md names, with a model of its own.
      {:ok, _} = Preferences.put(:tasks, %{harness: nil, model: "haiku", effort: nil})
      assert Preferences.get(:tasks) == %{model: "haiku", effort: nil}
      assert Preferences.get(:tasks, "second") == %{model: "opus", effort: "high"}

      assert {:ok, %Session{harness: "claude-code", model: "haiku", effort: "low"}} =
               Tasks.start_task(coordinator, %{brief: "a"})

      assert {:ok, %Session{harness: "second", model: "opus", effort: "high"}} =
               Tasks.start_task(coordinator, %{brief: "b", harness: "second"})

      # What the request names still comes first.
      assert {:ok, %Session{harness: "second", model: "fable", effort: "high"}} =
               Tasks.start_task(coordinator, %{brief: "c", harness: "second", model: "fable"})
    end

    test "can be Joseph's, apart from the tasks' harness" do
      {:ok, _} = Preferences.put(:coordinator, %{harness: "second", model: "sonnet"})

      assert {:ok, %Policy{coordinator_harness: "second", default_harness: "claude-code"}} =
               Preferences.policy()

      # A new conversation, since the one in progress keeps its harness.
      assert {:ok, %Session{harness: "second", model: "sonnet"}} = Coordinator.restart()
    end

    test "a harness that is not configured is refused, and one that goes is passed over" do
      assert {:error, {:unknown_harness, "nope"}} =
               Preferences.put(:tasks, %{harness: "nope", model: nil})

      {:ok, _} = Preferences.put(:tasks, %{harness: "second", model: "opus"})
      Application.put_env(:joseph, :harnesses, %{"claude-code" => Joseph.Harness.Fake})

      assert {:ok, %Policy{default_harness: "claude-code", default_model: nil}} =
               Preferences.policy()
    end

    test "clear/2 forgets the harness and that harness's choices" do
      {:ok, _} = Preferences.put(:tasks, %{harness: "second", model: "opus"})
      {:ok, _} = Preferences.clear(:tasks, "second")

      assert {:ok, %{harness: "claude-code", chosen_harness: nil}} = Preferences.describe(:tasks)
      assert Preferences.get(:tasks, "second") == %{model: nil, effort: nil}
    end
  end

  describe "Joseph" do
    test "is launched with the chosen model and effort, before those of AGENTS.md" do
      write_policy(@configured)
      {:ok, _} = Preferences.put(:coordinator, %{model: "fable", effort: nil})

      assert {:ok, %Session{model: "fable", effort: "high"}} = Coordinator.ensure_started()
    end

    test "keeps what it was launched with until a new conversation" do
      {:ok, first} = Coordinator.ensure_started()
      assert %Session{model: nil, effort: nil} = first

      {:ok, _} = Preferences.put(:coordinator, %{model: "opus", effort: "xhigh"})
      assert {:ok, %Session{id: id, model: nil, effort: nil}} = Coordinator.ensure_started()
      assert id == first.id

      assert {:ok, %Session{model: "opus", effort: "xhigh"} = second} = Coordinator.restart()
      assert second.id != first.id
    end

    test "is told the defaults in force and what it was launched with" do
      write_policy(@configured)
      {:ok, _} = Preferences.put(:tasks, %{model: "haiku", effort: nil})
      {:ok, _} = Preferences.put(:coordinator, %{model: nil, effort: "max"})

      {:ok, session} = Coordinator.ensure_started()
      instructions = Harness.context(session).instructions

      assert instructions =~
               "The defaults are the claude-code harness, model haiku and effort low."

      assert instructions =~ "with model opus and effort max."
    end
  end
end
