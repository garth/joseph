defmodule Joseph.MCP.WidgetFeedersTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Protocol
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Schedules
  alias Joseph.Schedules.{Scheduler, State}
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Widgets
  alias Joseph.Widgets.Requests

  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

  @spec_json %{
    "title" => "Calories",
    "icon" => "hero-fire",
    "data" => %{
      "values" => %{"eaten" => "number"},
      "series" => %{"daily" => %{"unit" => "kcal"}}
    },
    "body" => %{
      "type" => "stack",
      "children" => [
        %{"type" => "stat", "label" => "Eaten", "value" => %{"$value" => "eaten"}},
        %{"type" => "sparkline", "series" => %{"$series" => "daily"}}
      ]
    }
  }

  @append %{
    "widget" => "calories",
    "op" => "append_data",
    "values" => %{"eaten" => 1840},
    "series" => %{"daily" => [%{"t" => "2026-12-11T00:00:00Z", "v" => 1840}]}
  }

  setup do
    stop_sessions_on_exit()
    Schedules.reload()

    root =
      Path.join(System.tmp_dir!(), "joseph-widgetfeed-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))
    Application.put_env(:joseph, :widgets, write_interval: 0)

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :widgets)
      File.rm_rf!(root)
      File.rm_rf!(Paths.get(:vault))
      Schedules.reload()
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    schedule("calories-refresh")

    {:ok, %{"fed_by" => "calories-refresh"} = made} =
      call(coordinator, "create_widget", %{
        "id" => "calories",
        "spec" => @spec_json,
        "fed_by" => "calories-refresh"
      })

    refute Map.has_key?(made, "warning")
    feeder = feeder_run(coordinator, "calories-refresh")
    %{coordinator: coordinator, feeder: feeder}
  end

  defp schedule(id, extra \\ "") do
    {:ok, _} =
      Schedules.write(id, "---\nwhen: \"*/15 * * * *\"\n#{extra}---\nRefresh the calories.\n")
  end

  # A run of the schedule as the scheduler leaves it: a worker whose
  # origin names the schedule, and the schedule's latest run.
  defp feeder_run(coordinator, id) do
    task = running_session(%{parent_id: coordinator.id, name: id, origin: "schedule/" <> id})
    latest(id, task)
    task
  end

  # As the scheduler records a firing: the run and the version of the
  # schedule's file that started it.
  defp latest(id, task) do
    version = Schedules.get(id).version

    Repo.insert!(%State{id: id, last_session_id: task.id, last_session_version: version},
      on_conflict: {:replace, [:last_session_id, :last_session_version]},
      conflict_target: :id
    )
  end

  defp rpc(caller, method, params) do
    %{jsonrpc: "2.0", id: 1, method: method, params: params}
    |> Jason.encode!()
    |> Protocol.handle_line(caller)
    |> IO.iodata_to_binary()
    |> Jason.decode!()
  end

  defp call(caller, name, args) do
    case rpc(caller, "tools/call", %{name: name, arguments: args}) do
      %{"result" => %{"isError" => false, "structuredContent" => result}} -> {:ok, result}
      %{"result" => %{"isError" => true, "structuredContent" => %{"error" => m}}} -> {:error, m}
      other -> other
    end
  end

  defp reports(coordinator) do
    coordinator.id |> Sessions.list_inputs() |> Enum.map(&Jason.decode!(&1.body))
  end

  defp events(session, type),
    do: for(%{type: ^type} = e <- Sessions.list_events(session.id), do: e)

  defp values do
    {:ok, widget} = Widgets.get("calories")
    widget.values
  end

  describe "a feeder's data" do
    test "is applied at once, and Joseph reads it in the report that ends the task",
         %{feeder: f, coordinator: c} do
      assert {:ok, %{"status" => "applied", "version" => 1, "request" => id}} =
               call(f, "request_widget_change", @append)

      assert values() == %{"eaten" => 1840}
      assert {:ok, %{updated_by: "schedule calories-refresh"}} = Widgets.get("calories")

      # No report of its own, and the log keeps who wrote what, never the data.
      assert reports(c) == []
      assert [%{payload: payload}] = events(f, "widget_requested")
      assert payload["applied"] == true
      assert payload["by"] == "schedule/calories-refresh"
      refute Map.has_key?(payload, "request")
      refute inspect(payload) =~ "1840"

      # A repeat writes nothing more.
      assert {:ok, %{"status" => "applied", "request" => ^id}} =
               call(f, "request_widget_change", @append)

      assert length(events(f, "widget_requested")) == 1

      {:ok, _} = call(f, "complete_task", %{"outcome" => "Refreshed"})
      assert [%{"type" => "task_completed", "payload" => report}] = reports(c)

      assert [%{"request" => ^id, "widget" => "calories", "op" => "append_data"} = line] =
               report["widgets_applied"]

      assert line["summary"] =~ "1 value, 1 point"
      refute Map.has_key?(report, "widget_requests")

      # Joseph cannot apply it again, or reject it after the fact.
      assert {:ok, %{"already_decided" => true, "decision" => "applied"}} =
               call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})

      assert {:error, "already_decided: " <> _} =
               call(c, "apply_widget_request", %{"request" => id, "decision" => "reject"})
    end

    test "works for a task the scheduler really fired", %{coordinator: c} do
      schedule("calories-fired", "overlap: parallel\n")

      {:ok, _} =
        call(c, "update_widget", %{
          "id" => "calories",
          "spec" => @spec_json,
          "fed_by" => "calories-fired"
        })

      now = DateTime.utc_now()
      Scheduler.run(now)
      assert {"calories-fired", "started"} in Scheduler.run(DateTime.add(now, 3600, :second))

      [task] = for t <- Tasks.list_tasks(), t.origin == "schedule/calories-fired", do: t

      assert {:ok, %{"status" => "applied"}} = call(task, "request_widget_change", @append)
      assert values() == %{"eaten" => 1840}
    end

    test "set_data in complete_task is applied too", %{feeder: f, coordinator: c} do
      {:ok, _} =
        call(f, "complete_task", %{
          "outcome" => "Refreshed",
          "widget_requests" => [
            %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => 5}}
          ]
        })

      assert values() == %{"eaten" => 5}
      assert [%{"payload" => report}] = reports(c)
      assert [%{"op" => "set_data"}] = report["widgets_applied"]
      refute Map.has_key?(report, "widget_requests")
    end

    test "that is malformed is refused at once, as any request", %{feeder: f} do
      assert {:error, message} =
               call(f, "request_widget_change", put_in(@append, ["values", "eaten"], "lots"))

      assert message =~ "invalid_data"
      assert events(f, "widget_requested") == []
    end

    test "is held to one write a second for each widget", %{feeder: f, coordinator: c} do
      Application.put_env(:joseph, :widgets, write_interval: 3600)

      assert {:error, "rate_limited: " <> _} = call(f, "request_widget_change", @append)
      assert values() == %{}
      assert events(f, "widget_requested") == []
      assert reports(c) == []
    end
  end

  describe "everything else from a feeder goes to Joseph" do
    test "removals, spec changes, deletes and other widgets", %{feeder: f, coordinator: c} do
      {:ok, _} = Widgets.create("other", @spec_json)

      for args <- [
            %{"widget" => "calories", "op" => "remove_data", "values" => ["eaten"]},
            %{"widget" => "calories", "op" => "update", "spec" => @spec_json},
            %{"widget" => "calories", "op" => "delete"},
            %{"widget" => "other", "op" => "set_data", "values" => %{"eaten" => 1}}
          ] do
        assert {:ok, %{"status" => "sent"}} = call(f, "request_widget_change", args)
      end

      assert length(reports(c)) == 4
      assert values() == %{}
      assert {:ok, %{values: other}} = Widgets.get("other")
      assert other == %{}
    end
  end

  describe "a task that is not the widget's current feeder only asks" do
    defp sent?(task) do
      assert {:ok, %{"status" => "sent"}} = call(task, "request_widget_change", @append)
      values() == %{}
    end

    test "a run of another schedule", %{coordinator: c} do
      schedule("other-refresh")
      assert sent?(feeder_run(c, "other-refresh"))
    end

    test "a task Joseph started, whatever its name", %{coordinator: c} do
      assert sent?(running_session(%{parent_id: c.id, name: "calories-refresh"}))
    end

    test "a run whose origin only names a schedule in its name", %{coordinator: c} do
      task =
        running_session(%{parent_id: c.id, name: "schedule/calories-refresh", origin: "user"})

      latest("calories-refresh", task)
      assert sent?(task)
    end

    test "an older run of the schedule", %{feeder: old, coordinator: c} do
      _newer = feeder_run(c, "calories-refresh")
      assert sent?(old)
    end

    test "a run of a paused schedule", %{feeder: f} do
      schedule("calories-refresh", "paused: true\n")
      assert sent?(f)
    end

    test "a run of a deleted schedule", %{feeder: f} do
      :ok = Schedules.delete("calories-refresh")
      assert Schedules.get("calories-refresh") == nil
      assert sent?(f)
    end

    test "a run of a schedule that now sends to a session", %{feeder: f} do
      {:ok, _} =
        Schedules.write(
          "calories-refresh",
          "---\nwhen: \"*/15 * * * *\"\naction: send-to-session\nsession: coordinator\n---\nHi\n"
        )

      assert sent?(f)
    end

    test "once Joseph clears fed_by", %{feeder: f, coordinator: c} do
      {:ok, made} =
        call(c, "update_widget", %{"id" => "calories", "spec" => @spec_json, "fed_by" => nil})

      refute Map.has_key?(made, "fed_by")
      assert sent?(f)
    end

    test "a long-running session, even with a schedule's origin", %{coordinator: c} do
      task =
        running_session(%{
          kind: "long-running",
          parent_id: c.id,
          name: "ops",
          origin: "schedule/calories-refresh"
        })

      latest("calories-refresh", task)
      assert sent?(task)
    end
  end

  describe "a feeder that has ended" do
    test "is refused, by the tools and by its session's process", %{feeder: f} do
      {:ok, _} = Tasks.complete_task(f, %{outcome: "done"})
      assert {:error, message} = call(f, "request_widget_change", @append)
      assert message =~ "completed"
      assert {:error, :closed} = Requests.submit(f, @append)
      assert Requests.feeder(f) == :ask
      assert values() == %{}
    end

    test "a cancelled one too", %{feeder: f} do
      {:ok, _} = Sessions.cancel(f.id, %{reason: "stop"})
      assert {:error, :closed} = Requests.submit(f, @append)
      assert values() == %{}
    end
  end

  describe "fed_by" do
    test "only Joseph sets it: no request, spec or edit can", %{feeder: f, coordinator: c} do
      assert {:error, message} =
               call(f, "request_widget_change", %{
                 "widget" => "calories",
                 "op" => "update",
                 "spec" => Map.put(@spec_json, "fed_by", "mine")
               })

      assert message =~ "invalid_spec"

      assert {:error, message} =
               call(f, "request_widget_change", Map.put(@append, "fed_by", "mine"))

      assert message =~ "/fed_by"

      # A change of spec that Joseph applies keeps the feeder.
      {:ok, %{"request" => id}} =
        call(f, "request_widget_change", %{
          "widget" => "calories",
          "op" => "update",
          "spec" => @spec_json
        })

      assert {:error, message} =
               call(c, "apply_widget_request", %{
                 "request" => id,
                 "decision" => "edit",
                 "changes" => %{"fed_by" => "mine"}
               })

      assert message =~ "/changes/fed_by"

      {:ok, _} = call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})
      assert {:ok, %{fed_by: "calories-refresh", version: 2}} = Widgets.get("calories")

      # And so does one Joseph makes without naming it.
      {:ok, _} = call(c, "update_widget", %{"id" => "calories", "spec" => @spec_json})
      assert {:ok, %{fed_by: "calories-refresh"}} = Widgets.get("calories")
    end

    test "is kept in the front matter, shown and checked", %{coordinator: c} do
      dir = Widgets.dir()
      text = File.read!(Path.join([dir, "calories", "widget.md"]))
      assert text =~ "\nfed_by: calories-refresh\n"
      assert File.read!(Path.join(dir, "WIDGETS.md")) =~ "(fed by the schedule calories-refresh)"

      assert {:ok, %{"fed_by" => "calories-refresh"}} =
               call(c, "get_widget", %{"id" => "calories"})

      assert {:ok, %{"widgets" => [%{"fed_by" => "calories-refresh"}]}} =
               call(c, "list_widgets", %{})

      File.write!(
        Path.join([dir, "calories", "widget.md"]),
        String.replace(text, "fed_by: calories-refresh", "fed_by: \"../x\"")
      )

      assert {:ok, %{spec: nil, problems: [%{path: "fed_by"}]}} = Widgets.get("calories")
    end

    test "Joseph is told when the schedule cannot feed the widget", %{coordinator: c} do
      assert {:ok, %{"warning" => warning}} =
               call(c, "create_widget", %{"id" => "w2", "spec" => @spec_json, "fed_by" => "later"})

      assert warning =~ "no schedule later"

      assert {:error, message} =
               call(c, "create_widget", %{
                 "id" => "w3",
                 "spec" => @spec_json,
                 "fed_by" => "Bad Id"
               })

      assert message =~ "/fed_by"
    end

    test "is checked again under the lock as the write is made" do
      assert {:error, :not_fed_by} =
               Widgets.set_data("calories", %{"eaten" => 1},
                 only_if: fn widget ->
                   if widget.fed_by == "elsewhere", do: :ok, else: {:error, :not_fed_by}
                 end
               )

      assert values() == %{}
    end
  end
end
