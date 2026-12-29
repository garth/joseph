defmodule JosephWeb.SandboxMarkTest do
  # The mark on a task's card and page that says whether it runs inside
  # the sandbox or outside it, and which rule of the policy decided.
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    {:ok, joseph} = Coordinator.ensure_started()

    # A task's agent has an id of its own once its start is confirmed, and
    # for a task that must be sandboxed that is once the sandbox has said
    # from inside that it is there.
    tasks =
      for {name, sandbox, rule, native_id} <- [
            {"inside", true, "sandbox.repos.app=on", "native-inside"},
            {"required", true, "sandbox.repos.app=on", nil},
            {"outside", false, "sandbox.default=off", "native-outside"},
            {"unmarked", false, nil, "native-unmarked"}
          ],
          into: %{} do
        {:ok, task} = Tasks.start_task(joseph, %{brief: "a", name: name})
        # The start is over before the row is changed under the task.
        :sys.get_state(GenServer.whereis(Sessions.Server.via(task.id)))

        Sessions.get_session(task.id)
        |> Ecto.Changeset.change(
          sandbox: sandbox,
          sandbox_rule: rule,
          native_session_id: native_id
        )
        |> Repo.update!()

        {name, task}
      end

    %{tasks: tasks}
  end

  test "a card says inside or outside, with the rule for a screen reader", context do
    %{conn: conn, tasks: tasks} = context
    %{"inside" => inside, "outside" => outside, "unmarked" => unmarked} = tasks
    required = tasks["required"]

    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "#task-#{inside.id}-sandbox[data-sandbox=inside] .hero-shield-check-mini"
           )

    assert has_element?(view, "#task-#{inside.id}-sandbox", "In the sandbox")

    # A task that must be sandboxed and whose start is not confirmed says
    # what is required of it, and does not say that it is so.
    assert has_element?(
             view,
             "#task-#{required.id}-sandbox[data-sandbox=required] .hero-shield-exclamation-mini"
           )

    assert has_element?(view, "#task-#{required.id}-sandbox", "Sandbox required")
    refute has_element?(view, "#task-#{required.id}-sandbox", "In the sandbox")
    refute has_element?(view, "#task-#{required.id}-sandbox .text-warning")
    assert has_element?(view, "#task-#{outside.id}-sandbox .text-warning")

    assert has_element?(
             view,
             "#task-#{outside.id}-sandbox[data-sandbox=outside][title*='sandbox.default=off']",
             "Outside the sandbox"
           )

    assert has_element?(view, "#task-#{outside.id}-sandbox .sr-only", "(sandbox.default=off)")

    # A task started on a server with no sandbox has nothing to say.
    refute has_element?(view, "#task-#{unmarked.id}-sandbox")
  end

  test "the task's page writes the rule out", %{conn: conn, tasks: tasks} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{tasks["outside"].id}")

    assert has_element?(
             view,
             "#session-sandbox[data-sandbox=outside]",
             "Outside the sandbox (sandbox.default=off)"
           )

    refute has_element?(view, "#session-sandbox .sr-only")

    {:ok, view, _html} = live(conn, ~p"/sessions/#{tasks["inside"].id}")
    assert has_element?(view, "#session-sandbox[data-sandbox=inside]", "In the sandbox")

    {:ok, view, _html} = live(conn, ~p"/sessions/#{tasks["required"].id}")

    assert has_element?(
             view,
             "#session-sandbox[data-sandbox=required]",
             "Sandbox required (sandbox.repos.app=on)"
           )

    {:ok, view, _html} = live(conn, ~p"/sessions/#{tasks["unmarked"].id}")
    refute has_element?(view, "#session-sandbox")
  end
end
