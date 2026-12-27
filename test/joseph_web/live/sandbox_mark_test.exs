defmodule JosephWeb.SandboxMarkTest do
  # The mark on a task's card and page that says whether it runs inside
  # the sandbox or outside it, and which rule of the policy decided.
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Repo
  alias Joseph.Tasks

  setup do
    {:ok, joseph} = Coordinator.ensure_started()

    tasks =
      for {name, sandbox, rule} <- [
            {"inside", true, "sandbox.repos.app=on"},
            {"outside", false, "sandbox.default=off"},
            {"unmarked", false, nil}
          ],
          into: %{} do
        {:ok, task} = Tasks.start_task(joseph, %{brief: "a", name: name})
        task |> Ecto.Changeset.change(sandbox: sandbox, sandbox_rule: rule) |> Repo.update!()
        {name, task}
      end

    %{tasks: tasks}
  end

  test "a card says inside or outside, with the rule for a screen reader", context do
    %{conn: conn, tasks: %{"inside" => inside, "outside" => outside, "unmarked" => unmarked}} =
      context

    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "#task-#{inside.id}-sandbox[data-sandbox=inside] .hero-shield-check-mini"
           )

    assert has_element?(view, "#task-#{inside.id}-sandbox", "In the sandbox")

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

    {:ok, view, _html} = live(conn, ~p"/sessions/#{tasks["unmarked"].id}")
    refute has_element?(view, "#session-sandbox")
  end
end
