defmodule JosephWeb.WorkspacesScaleTest do
  # The workspaces overlay on a server of the size of the live one, where
  # opening it once held the page for seconds: 16 repositories with 190
  # worktrees between them and 170 scratch areas, each with a task.
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces.{Sizes, Workspace}

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-wsscale-#{System.unique_integer([:positive])}")
    repos = for n <- 1..16, into: %{}, do: {"repo#{n}", Path.join(root, "repo#{n}")}
    Enum.each(repos, fn {_name, path} -> File.mkdir_p!(path) end)
    Application.put_env(:joseph, :repos, repos)

    # A size server of the test's own that only notes what it is asked.
    test = self()
    name = :"sizes_#{System.unique_integer([:positive])}"

    measure = fn path ->
      send(test, {:measured, path})
      {:ok, 4096, false}
    end

    start_supervised!({Sizes, name: name, measure: measure})
    Application.put_env(:joseph, :workspace_sizes, server: name)

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      Application.delete_env(:joseph, :workspace_sizes)
      File.rm_rf!(root)
    end)

    now = DateTime.utc_now()

    rows =
      for n <- 1..360 do
        at = DateTime.add(now, -n * 60, :second)

        {type, repo} =
          if n <= 190, do: {"repo", "repo#{rem(n, 16) + 1}"}, else: {"scratch", nil}

        %{
          id: Ecto.UUID.generate(),
          type: type,
          repo: repo,
          branch: repo && "branch-#{n}",
          lane: repo && "branch",
          path: Path.join([root, type, "#{n}"]),
          inserted_at: at,
          updated_at: at
        }
      end

    Repo.insert_all(Workspace, rows)

    Repo.insert_all(
      Session,
      for row <- rows do
        %{
          id: Ecto.UUID.generate(),
          kind: "worker",
          name: "Task #{row.path}",
          status: "completed",
          origin: "user",
          priority: 0,
          workspace_id: row.id,
          created_at: row.inserted_at,
          updated_at: row.updated_at
        }
      end
    )

    %{root: root, sizes: name}
  end

  defp panel(view) do
    view
    |> element("#workspaces-portal")
    |> render()
    |> String.replace(~r{</?template[^>]*>}, "")
    |> LazyHTML.from_fragment()
  end

  defp count(view, selector), do: view |> panel() |> LazyHTML.query(selector) |> Enum.count()

  defp measured do
    receive do
      {:measured, path} -> [path | measured()]
    after
      100 -> []
    end
  end

  test "opening draws and measures the top level alone, and soon", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    {micros, _} =
      :timer.tc(fn ->
        view |> element("#workspaces-toggle") |> render_click()
        render_async(view, 5_000)
      end)

    # 16 repositories and the scratch group.
    assert count(view, "#workspaces-list > li") == 17
    assert count(view, "#workspaces-list li") == 17
    assert length(measured()) == 16

    # Generous, for a busy machine: it took 5.5 seconds before the fix,
    # and about 150 milliseconds after it.
    assert micros < 2_000_000

    # A group opened draws and measures one page.
    view |> with_target("#workspaces-menu") |> render_click("expand", %{"id" => "scratch-areas"})
    assert count(view, "#workspace-scratch-areas-children > li") == 10
    assert length(measured()) == 10
  end

  test "Esc and the close button answer while the list is still being read", %{conn: conn} do
    test = self()

    list = fn ->
      send(test, {:listing, self()})

      receive do
        :go -> Joseph.Workspaces.Overview.list()
      end
    end

    Application.put_env(:joseph, :workspace_sizes,
      server: Application.get_env(:joseph, :workspace_sizes)[:server],
      list: list
    )

    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#workspaces-toggle") |> render_click()
    assert_receive {:listing, lister}

    assert count(view, "#workspaces-loading[role=status]") == 1

    assert view |> panel() |> LazyHTML.query("#workspaces-summary") |> LazyHTML.text() =~
             "Reading"

    view |> element("#workspaces-menu") |> render_keydown(%{"key" => "Escape"})
    assert count(view, "#workspaces-panel") == 0
    # The read is given up with the overlay.
    refute Process.alive?(lister)

    view |> element("#workspaces-toggle") |> render_click()
    assert_receive {:listing, _lister}
    view |> with_target("#workspaces-menu") |> render_click("close", %{})
    assert count(view, "#workspaces-panel") == 0

    # Opened again and let through, the list comes.
    view |> element("#workspaces-toggle") |> render_click()
    assert_receive {:listing, lister}
    send(lister, :go)
    render_async(view)
    assert count(view, "#workspaces-list > li") == 17
  end

  test "a burst of figures is drawn in one update", %{conn: conn, root: root} do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#workspaces-toggle") |> render_click()
    render_async(view)
    measured()

    :erlang.trace(view.pid, true, [:receive])

    for n <- 1..16 do
      path = Path.join(root, "repo#{n}")

      send(
        view.pid,
        {:workspace_size, path, %{bytes: n * 1024, partial: false, error: nil, at: 0}}
      )
    end

    Process.sleep(600)
    :erlang.trace(view.pid, false, [:receive])

    updates =
      Stream.repeatedly(fn ->
        receive do
          {:trace, _pid, :receive, {:phoenix, :send_update, _update}} -> :update
          {:trace, _pid, :receive, _other} -> :other
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(& &1)
      |> Enum.count(&(&1 == :update))

    assert updates == 1

    text = view |> panel() |> LazyHTML.query("#workspace-repo-repo16-size") |> LazyHTML.text()
    assert text =~ "16 KB"
  end
end
