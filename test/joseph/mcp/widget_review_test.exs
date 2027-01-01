defmodule Joseph.MCP.WidgetReviewTest do
  @moduledoc """
  The defects a review of widget requests and feeders (PRs #122 and #124)
  found, one `describe` for each, each test failing before its fix.
  """

  use Joseph.DataCase

  import Ecto.Query, only: [from: 2]
  import Joseph.SessionHelpers

  alias Joseph.MCP.Protocol
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Schedules
  alias Joseph.Schedules.{Scheduler, State}
  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias Joseph.Tasks
  alias Joseph.Tasks.Endings
  alias Joseph.Widgets
  alias Joseph.Widgets.Requests

  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

  @spec_json %{
    "title" => "Calories",
    "icon" => "hero-fire",
    "data" => %{
      "values" => %{"eaten" => "number", "at" => "instant"},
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
      Path.join(System.tmp_dir!(), "joseph-widgetreview-#{System.unique_integer([:positive])}")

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

    {:ok, _} =
      call(coordinator, "create_widget", %{
        "id" => "calories",
        "spec" => @spec_json,
        "fed_by" => "calories-refresh"
      })

    worker = running_session(%{parent_id: coordinator.id, name: "gather"})
    feeder = feeder_run(coordinator, "calories-refresh")
    %{coordinator: coordinator, feeder: feeder, worker: worker}
  end

  defp schedule(id, extra \\ "", text \\ "Refresh the calories.") do
    {:ok, _} = Schedules.write(id, "---\nwhen: \"*/15 * * * *\"\n#{extra}---\n#{text}\n")
  end

  defp feeder_run(coordinator, id) do
    task = running_session(%{parent_id: coordinator.id, name: id, origin: "schedule/" <> id})
    latest(id, task)
    task
  end

  defp latest(id, task) do
    version = Schedules.get(id).version

    Repo.insert!(%State{id: id, last_session_id: task.id, last_session_version: version},
      on_conflict: {:replace, [:last_session_id, :last_session_version]},
      conflict_target: :id
    )
  end

  defp rpc(caller, method, params) do
    line = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    test = self()

    :ok =
      Protocol.serve(line, caller, fn reply ->
        send(test, {:reply, reply})
        :ok
      end)

    assert_received {:reply, reply}
    reply |> IO.iodata_to_binary() |> Jason.decode!()
  end

  defp call(caller, name, args) do
    case rpc(caller, "tools/call", %{name: name, arguments: args}) do
      %{"result" => %{"isError" => false, "structuredContent" => result}} -> {:ok, result}
      %{"result" => %{"isError" => true, "structuredContent" => %{"error" => m}}} -> {:error, m}
      other -> other
    end
  end

  defp request(caller, args), do: call(caller, "request_widget_change", args)

  defp decide(c, id, decision \\ "apply"),
    do: call(c, "apply_widget_request", %{"request" => id, "decision" => decision})

  defp reports(session) do
    session.id |> Sessions.list_inputs() |> Enum.map(&Jason.decode!(&1.body))
  end

  defp events(session, type),
    do: for(%{type: ^type} = e <- Sessions.list_events(session.id), do: e)

  defp values do
    {:ok, widget} = Widgets.get("calories")
    widget.values
  end

  defp pid(session), do: GenServer.whereis(Joseph.Sessions.Server.via(session.id))

  # Waits until `pid` is waiting for a lock: a `:global` one, or its turn
  # at a vault folder's (`Joseph.Vault.Queue`).
  defp wait_for_lock(pid, tries \\ 200) do
    {:current_stacktrace, stack} = Process.info(pid, :current_stacktrace)

    cond do
      Enum.any?(stack, &(elem(&1, 0) in [:global, Joseph.Vault.Queue])) -> :ok
      tries == 0 -> flunk("#{inspect(pid)} never waited for the lock")
      true -> Process.sleep(10) && wait_for_lock(pid, tries - 1)
    end
  end

  # Waits until `pid` is waiting for the answer to a call.
  defp wait_for_call(pid, tries \\ 200) do
    {:current_stacktrace, stack} = Process.info(pid, :current_stacktrace)

    cond do
      Enum.any?(stack, &(elem(&1, 0) == :gen)) -> :ok
      tries == 0 -> flunk("#{inspect(pid)} never made its call")
      true -> Process.sleep(10) && wait_for_call(pid, tries - 1)
    end
  end

  # Holds the widgets' lock in a process of its own until it is sent a
  # function, which it runs under the lock before letting go.
  defp hold_widgets_lock do
    test = self()

    holder =
      Task.async(fn ->
        Widgets.exclusive(fn ->
          send(test, :held)

          receive do
            {:run, fun} -> fun.()
          end
        end)
      end)

    assert_receive :held
    holder
  end

  defp release(holder, fun \\ fn -> :ok end) do
    send(holder.pid, {:run, fun})
    Task.await(holder)
  end

  describe "1. a schedule id used again" do
    test "a deleted schedule's run does not feed the schedule made again in its place",
         %{feeder: old} do
      :ok = Schedules.delete("calories-refresh")
      assert Repo.get(State, "calories-refresh") == nil

      # The same file again, so the same version.
      schedule("calories-refresh")
      assert Requests.feeder(old) == :ask
      assert {:ok, %{"status" => "sent"}} = request(old, @append)
      assert values() == %{}
    end

    test "a run of a schedule since replaced does not feed it", %{feeder: old} do
      schedule("calories-refresh", "", "Refresh the calories, from the new source.")
      assert Requests.feeder(old) == :ask
      assert {:ok, %{"status" => "sent"}} = request(old, @append)
      assert values() == %{}
    end

    test "the old run does not hold back the new schedule's firing", %{feeder: old} do
      :ok = Schedules.delete("calories-refresh")
      schedule("calories-refresh", "", "Something else.")

      now = DateTime.utc_now()
      Scheduler.run(now)
      assert {"calories-refresh", "started"} in Scheduler.run(DateTime.add(now, 3600, :second))

      [task] =
        for t <- Tasks.list_tasks(),
            t.origin == "schedule/calories-refresh",
            t.id != old.id,
            do: t

      assert {:ok, "calories-refresh", _version} = Requests.feeder(task)
    end

    test "a schedule whose file was removed by hand loses its state", %{feeder: old} do
      File.rm!(Path.join(Joseph.Vault.location(:schedules), "calories-refresh.md"))
      Schedules.reload()
      Scheduler.run(DateTime.utc_now())
      assert Repo.get(State, "calories-refresh") == nil

      schedule("calories-refresh")
      assert Requests.feeder(old) == :ask
    end
  end

  describe "2. revoking a feeder and its write" do
    test "a schedule paused while the write waits for the lock stops the write", %{feeder: f} do
      session = pid(f)
      :ok = :sys.suspend(session)
      request = Task.async(fn -> request(f, @append) end)

      # The dry run is done and the record waits for the session's process.
      wait_for_call(request.pid)
      holder = hold_widgets_lock()
      :ok = :sys.resume(session)

      # The run was current when the session looked; the write now waits
      # for the lock, and the schedule is paused before it gets it.
      wait_for_lock(session)
      release(holder, fn -> {:ok, _} = Schedules.set("calories-refresh", "paused", true) end)

      assert {:ok, %{"status" => "sent"}} = Task.await(request)
      assert values() == %{}
    end

    test "pausing a schedule waits for a write under way", %{feeder: f} do
      holder = hold_widgets_lock()
      pause = Task.async(fn -> Schedules.set("calories-refresh", "paused", true) end)
      refute Task.yield(pause, 200)
      release(holder)
      assert {:ok, %{paused: true}} = Task.await(pause)
      assert Requests.feeder(f) == :ask
    end
  end

  describe "3. a conversation that ends while a decision waits" do
    test "decides nothing and says so", %{worker: w, coordinator: c} do
      {:ok, %{"request" => id}} = request(w, Map.put(@append, "widget", "calories"))

      test = self()

      lock =
        Task.async(fn ->
          :global.trans({{Requests, id}, self()}, fn ->
            send(test, :held)

            receive do
              :go -> :ok
            end
          end)
        end)

      assert_receive :held
      deciding = Task.async(fn -> Requests.decide(c, id, "apply") end)
      wait_for_lock(deciding.pid)

      {:ok, _} = Sessions.cancel(c.id, %{reason: "new conversation"})
      send(lock.pid, :go)
      Task.await(lock)

      assert {:error, :conversation_ended} = Task.await(deciding)
      assert values() == %{}
      assert events(w, "widget_request_decided") == []
    end
  end

  describe "4. a request is bound to the widget it was made for" do
    test "a widget deleted and made again", %{worker: w, coordinator: c} do
      {:ok, %{"request" => id}} = request(w, %{"widget" => "calories", "op" => "delete"})

      {:ok, _} = Widgets.delete("calories", now: ~U[2026-12-12 10:00:00Z])
      {:ok, _} = Widgets.create("calories", @spec_json, now: ~U[2026-12-12 10:00:05Z])

      assert {:error, "widget_changed: " <> _} = decide(c, id)
      assert {:ok, _} = Widgets.get("calories")
      assert events(w, "widget_request_decided") == []
    end

    test "a widget restored, or given a new spec", %{worker: w, coordinator: c} do
      {:ok, %{"request" => data}} = request(w, Map.put(@append, "widget", "calories"))
      {:ok, _} = Widgets.delete("calories")
      {:ok, _} = Widgets.restore("calories")
      assert {:error, "widget_changed: " <> _} = decide(c, data)

      {:ok, %{"request" => again}} =
        request(w, %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => 2}})

      {:ok, _} = Widgets.update("calories", Map.put(@spec_json, "title", "Kcal"))
      assert {:error, "widget_changed: " <> _} = decide(c, again)
      assert values() == %{}
    end

    test "data set since keeps the request's widget the same", %{worker: w, coordinator: c} do
      {:ok, %{"request" => id}} = request(w, Map.put(@append, "widget", "calories"))
      {:ok, _} = Widgets.set_data("calories", %{"eaten" => 1})
      assert {:ok, %{"decision" => "applied"}} = decide(c, id)
    end

    test "a widget cannot be made in the second its namesake was deleted" do
      {:ok, _} = Widgets.delete("calories", now: ~U[2026-12-12 10:00:00Z])

      assert {:error, {:rate_limited, 1}} =
               Widgets.create("calories", @spec_json, now: ~U[2026-12-12 10:00:00.700Z])

      assert {:ok, _} = Widgets.create("calories", @spec_json, now: ~U[2026-12-12 10:00:01Z])
    end
  end

  describe "5. a completion that is refused" do
    test "for unread input writes no feeder's data and keeps no request",
         %{feeder: f, coordinator: c} do
      {:ok, _} = Sessions.send_input(f.id, %{body: "one more thing", sender: "session/" <> c.id})

      args = %{
        "outcome" => "Refreshed",
        "widget_requests" => [
          %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => 5}},
          %{"widget" => "calories", "op" => "delete"}
        ]
      }

      assert {:error, message} = call(f, "complete_task", args)
      assert message =~ "one more thing"
      assert values() == %{}
      assert events(f, "widget_requested") == []

      # Completed later without them: none of the first call's comes back.
      assert {:ok, _} = call(f, "complete_task", %{"outcome" => "Refreshed"})
      assert [report] = for(r <- reports(c), r["type"] == "task_completed", do: r)
      refute Map.has_key?(report["payload"], "widget_requests")
      refute Map.has_key?(report["payload"], "widgets_applied")
    end

    test "for the limit a minute records nothing", %{worker: w} do
      Application.put_env(:joseph, :widgets, max_requests_per_minute: 3, write_interval: 0)

      for n <- 1..2 do
        {:ok, _} =
          request(w, %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => n}})
      end

      list =
        for n <- 3..4,
            do: %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => n}}

      assert {:error, message} =
               call(w, "complete_task", %{"outcome" => "x", "widget_requests" => list})

      assert message =~ "rate_limited"
      assert length(events(w, "widget_requested")) == 2
      assert Sessions.get_session(w.id).status == "running"
    end

    # The case the docs review gave: five requests, then eight in
    # complete_task, past the limit of ten a minute. On fd6d436 the first
    # five of the eight were kept, the feeder's data among them written,
    # and then the completion was refused as rate_limited.
    test "past the limit a minute, after five requests, takes none of eight",
         %{feeder: f, coordinator: c} do
      for n <- 1..5 do
        assert {:ok, %{"status" => "applied"}} =
                 request(f, %{
                   "widget" => "calories",
                   "op" => "set_data",
                   "values" => %{"eaten" => n}
                 })
      end

      assert values() == %{"eaten" => 5}

      list =
        for(
          n <- 101..104,
          do: %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => n}}
        ) ++
          [
            %{"widget" => "calories", "op" => "delete"},
            %{"widget" => "calories", "op" => "remove_data", "values" => ["eaten"]},
            %{"widget" => "calories", "op" => "update", "spec" => @spec_json},
            Map.put(@append, "reason", "Refresh at 19:30")
          ]

      assert length(list) == 8

      assert {:error, message} =
               call(f, "complete_task", %{"outcome" => "Refreshed", "widget_requests" => list})

      assert message =~ "rate_limited"
      assert values() == %{"eaten" => 5}
      assert length(events(f, "widget_requested")) == 5
      assert Sessions.get_session(f.id).status == "running"
      assert reports(c) == []
    end

    test "after some writes keeps their record and no request for Joseph",
         %{feeder: f, coordinator: c} do
      Application.put_env(:joseph, :widgets, write_interval: 3600)
      # The widget was made long enough ago for one write.
      {:ok, widget} = Widgets.get("calories")

      File.write!(
        widget_file(),
        String.replace(File.read!(widget_file()), stamp(widget.modified), "2026-01-01T00:00:00Z")
      )

      list = [
        %{"widget" => "calories", "op" => "delete"},
        %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => 5}},
        %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => 6}}
      ]

      assert {:error, message} =
               call(f, "complete_task", %{"outcome" => "x", "widget_requests" => list})

      assert message =~ "widget_requests/2: rate_limited"
      assert values() == %{"eaten" => 5}
      assert [%{payload: %{"applied" => true}}] = events(f, "widget_requested")
      assert Sessions.get_session(f.id).status == "running"
      assert reports(c) == []
    end
  end

  defp widget_file, do: Path.join([Widgets.dir(), "calories", "widget.md"])
  defp stamp(at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  describe "6. limits come before the costly checks" do
    test "a task over its limit is refused without waiting for the widgets", %{worker: w} do
      Application.put_env(:joseph, :widgets, max_requests_per_minute: 1, write_interval: 0)
      {:ok, _} = request(w, Map.put(@append, "widget", "calories"))

      holder = hold_widgets_lock()
      # A data request, whose dry run needs the widgets' lock.
      over =
        Task.async(fn ->
          request(w, %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => 2}})
        end)

      result = Task.yield(over, 1000)
      release(holder)

      assert {:ok, {:error, "rate_limited: " <> _}} = result
    end

    test "a reason and a key are held to so many bytes", %{worker: w} do
      # 300 characters, each a letter with combining marks.
      heavy = String.duplicate("é̂̃̄", 300)
      assert String.length(heavy) == 300

      assert {:error, "invalid_request:" <> m} =
               request(w, Map.put(@append, "reason", heavy))

      assert m =~ "/reason"

      assert {:error, "invalid_request:" <> m} =
               request(w, Map.put(@append, "key", String.duplicate("k", 201)))

      assert m =~ "/key"
    end
  end

  describe "7. what a request keeps" do
    test "a key is kept only as a hash", %{worker: w} do
      key = "token=abcdef0123456789abcdef0123"
      {:ok, _} = request(w, Map.put(@append, "key", key))
      [%{payload: payload}] = events(w, "widget_requested")
      refute inspect(payload) =~ "abcdef0123456789"

      # And still finds the first request.
      {:ok, %{"request" => id}} = request(w, Map.put(@append, "key", key))
      assert id == payload["id"]
    end

    test "a range to remove takes nothing but name, from and to", %{worker: w} do
      assert {:error, "invalid_data:" <> m} =
               request(w, %{
                 "widget" => "calories",
                 "op" => "remove_data",
                 "series" => [%{"name" => "daily", "from" => "2026-12-01", "note" => "anything"}]
               })

      assert m =~ "no note"
      assert events(w, "widget_requested") == []
    end

    test "a value under a secret's name is refused", %{coordinator: c} do
      spec = put_in(@spec_json, ["data", "values", "api_token"], "string")
      {:ok, _} = call(c, "update_widget", %{"id" => "calories", "spec" => spec})

      assert {:error, "refused: it looks like it holds a password" <> _} =
               call(c, "set_widget_data", %{
                 "id" => "calories",
                 "values" => %{"api_token" => "abc123def456ghi789"}
               })
    end
  end

  describe "8. get_task and a request's data" do
    test "shows what a request is, never its data", %{worker: w, coordinator: c} do
      {:ok, _} =
        request(w, Map.merge(@append, %{"widget" => "calories", "reason" => "Heart rate 61"}))

      {:ok, %{"events" => events}} = call(c, "get_task", %{"task_id" => w.id})

      [%{"payload" => payload}] = for e <- events, e["type"] == "widget_requested", do: e
      refute Map.has_key?(payload, "request")
      refute Map.has_key?(payload, "reason")
      refute Map.has_key?(payload, "key")
      assert payload["summary"] =~ "append_data to calories"
      assert is_integer(payload["bytes"])
      refute inspect(events) =~ "1840"
    end

    test "a long-running session reads only the tasks under it", %{coordinator: c, worker: w} do
      ops = running_session(%{kind: "long-running", parent_id: c.id, name: "ops"})
      child = running_session(%{parent_id: ops.id, name: "child"})

      assert {:ok, _} = call(ops, "get_task", %{"task_id" => child.id})
      assert {:error, message} = call(ops, "get_task", %{"task_id" => w.id})
      assert message =~ "you may read a task you started"
    end
  end

  describe "10. a decision whose files and records could part" do
    test "an update refused for a limit removes no series", %{coordinator: c} do
      {:ok, _} =
        call(c, "append_widget_data", %{"id" => "calories", "series" => @append["series"]})

      series = Path.join([Widgets.dir(), "calories", "series", "daily.csv"])
      assert File.exists?(series)

      Application.put_env(:joseph, :widgets, max_spec_bytes: 1500, write_interval: 0)

      no_series =
        @spec_json
        |> put_in(["data", "series"], %{})
        |> put_in(["body", "children"], [hd(@spec_json["body"]["children"])])

      assert {:error, {:limit, _}} =
               Widgets.update("calories", no_series,
                 drop_data: true,
                 notes: String.duplicate("n", 1200)
               )

      assert File.exists?(series)
    end

    test "a decision whose copy never reached the task's log is found from Joseph's",
         %{worker: w, coordinator: c} do
      {:ok, %{"request" => id}} = request(w, Map.put(@append, "widget", "calories"))
      assert {:ok, %{"decision" => "applied", "version" => 1}} = decide(c, id)
      assert [_mark] = events(w, "widget_request_deciding")

      # As if the copy had failed.
      Repo.delete_all(
        from e in Event, where: e.session_id == ^w.id and e.type == "widget_request_decided"
      )

      assert {:ok, %{"already_decided" => true, "decision" => "applied"}} = decide(c, id)
      assert {:error, "already_decided: " <> _} = decide(c, id, "reject")
      assert [_copy] = events(w, "widget_request_decided")
      assert [_changed] = for(e <- events(c, "widget_changed"), e.payload["request"] == id, do: e)
    end
  end

  describe "11. requests and writes reach Joseph" do
    test "from a task an ops session started", %{coordinator: c} do
      ops = running_session(%{kind: "long-running", parent_id: c.id, name: "ops"})
      child = running_session(%{parent_id: ops.id, name: "child"})

      {:ok, %{"request" => id}} = request(child, Map.put(@append, "widget", "calories"))
      assert [%{"type" => "widget_request", "payload" => %{"request" => ^id}}] = reports(c)
      assert reports(ops) == []

      {:ok, _} =
        call(child, "complete_task", %{
          "outcome" => "x",
          "widget_requests" => [%{"widget" => "calories", "op" => "delete"}]
        })

      assert [%{"type" => "task_completed"}] = reports(ops)

      assert [_, %{"type" => "widget_requests", "payload" => %{"widget_requests" => [_]}}] =
               reports(c)
    end

    test "a request Joseph could not be told of says so, and its repeat tells Joseph",
         %{worker: w, coordinator: c} do
      {:ok, _} = Sessions.cancel(c.id, %{reason: "new conversation"})

      assert {:error, "not_delivered: " <> _} = request(w, Map.put(@append, "widget", "calories"))
      [%{payload: %{"id" => id}}] = events(w, "widget_requested")

      joseph = running_session(%{kind: "coordinator", name: "coordinator"})

      assert {:ok, %{"request" => ^id, "status" => "sent"}} =
               request(w, Map.put(@append, "widget", "calories"))

      assert [%{"type" => "widget_request", "payload" => %{"request" => ^id}}] = reports(joseph)

      # Once more changes nothing for a Joseph that has it.
      assert {:ok, _} = request(w, Map.put(@append, "widget", "calories"))
      assert length(reports(joseph)) == 1
    end

    test "a task the server fails reports what it wrote as a feeder", %{feeder: f, coordinator: c} do
      {:ok, %{"status" => "applied"}} = request(f, @append)

      ending = %{
        type: "task_failed",
        sender: "server",
        payload: %{reason: "harness_error: gone"},
        artefacts: [],
        before: nil
      }

      {:ok, _} = Sessions.finish(f.id, "failed", %{}, ending)
      :ok = Endings.settle(f.id)

      assert [%{"type" => "task_failed", "payload" => payload}] = reports(c)
      assert [%{"op" => "append_data"}] = payload["widgets_applied"]
    end
  end

  describe "12. limits on everything the widgets take" do
    test "making and changing a widget count towards the total" do
      Application.put_env(:joseph, :widgets, max_total_bytes: 2000, write_interval: 0)

      assert {:error, {:limit, "the widgets would take" <> _}} =
               Widgets.create(
                 "more",
                 Map.put(@spec_json, "description", String.duplicate("d", 270)),
                 notes: String.duplicate("n", 1000)
               )

      assert {:error, {:limit, "the widgets would take" <> _}} =
               Widgets.update("calories", @spec_json, notes: String.duplicate("n", 2000))
    end

    test "deleted copies do not count, and the oldest go past the limit" do
      Application.put_env(:joseph, :widgets, max_deleted: 2, write_interval: 0)

      for {id, n} <- Enum.with_index(~w(a b c)) do
        at = DateTime.add(~U[2026-12-12 10:00:00Z], n * 10)
        {:ok, _} = Widgets.create(id, @spec_json, now: at)
        {:ok, _} = Widgets.delete(id, now: DateTime.add(at, 5))
      end

      assert Enum.map(Widgets.deleted(), & &1.id) == ~w(c b)
      assert File.ls!(Path.join(Widgets.dir(), ".deleted")) |> length() == 2

      # Room for the widgets in use and a little more, not for the copies.
      deleted = du(Path.join(Widgets.dir(), ".deleted"))
      live = du(Widgets.dir()) - deleted
      assert deleted > 1000

      Application.put_env(:joseph, :widgets,
        max_deleted: 2,
        max_total_bytes: live + 500,
        write_interval: 0
      )

      assert {:ok, _} = Widgets.set_data("calories", %{"eaten" => 1})
    end

    test "a restore that would pass the total is refused" do
      {:ok, _} = Widgets.delete("calories")
      Application.put_env(:joseph, :widgets, max_total_bytes: 100, write_interval: 0)
      assert {:error, {:limit, _}} = Widgets.restore("calories")
      assert {:error, :not_found} = Widgets.get("calories")
    end
  end

  defp du(path) do
    case File.lstat!(path) do
      %{type: :directory} ->
        path |> File.ls!() |> Enum.map(&du(Path.join(path, &1))) |> Enum.sum()

      %{size: size} ->
        size
    end
  end

  describe "13. the limit on writes from tasks" do
    test "holds deletes", %{worker: w, coordinator: c} do
      Application.put_env(:joseph, :widgets, write_interval: 3600)
      {:ok, %{"request" => id}} = request(w, %{"widget" => "calories", "op" => "delete"})
      assert {:error, "rate_limited: " <> _} = decide(c, id)
      assert {:ok, _} = Widgets.get("calories")
    end

    test "holds a widget made again in place of one just deleted", %{worker: w, coordinator: c} do
      {:ok, _} = Widgets.delete("calories", now: DateTime.add(DateTime.utc_now(), -5))
      Application.put_env(:joseph, :widgets, write_interval: 3600)

      {:ok, %{"request" => id}} =
        request(w, %{"widget" => "calories", "op" => "create", "spec" => @spec_json})

      assert {:error, "rate_limited: " <> _} = decide(c, id)
      assert {:error, :not_found} = Widgets.get("calories")
    end

    test "counts from the end of the second of the last write" do
      Application.put_env(:joseph, :widgets, write_interval: 1)
      {:ok, _} = Widgets.create("timed", @spec_json, now: ~U[2026-12-12 09:00:00Z])
      {:ok, _} = Widgets.set_data("timed", %{"eaten" => 1}, now: ~U[2026-12-12 10:00:00.900Z])

      # 0.2 seconds after the last write, which its file keeps as 10:00:00.
      assert {:error, {:rate_limited, 1}} =
               Widgets.set_data("timed", %{"eaten" => 2},
                 now: ~U[2026-12-12 10:00:01.100Z],
                 min_interval: true
               )

      assert {:ok, _} =
               Widgets.set_data("timed", %{"eaten" => 2},
                 now: ~U[2026-12-12 10:00:02.000Z],
                 min_interval: true
               )
    end
  end

  describe "14. a repeat" do
    test "gets its first answer though the widget has changed since", %{worker: w, coordinator: c} do
      args = %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => 3}}
      {:ok, %{"request" => id}} = request(w, args)

      spec = Map.put(@spec_json, "data", %{"values" => %{}, "series" => %{"daily" => %{}}})
      spec = put_in(spec, ["body", "children"], [List.last(@spec_json["body"]["children"])])
      {:ok, _} = call(c, "update_widget", %{"id" => "calories", "spec" => spec})

      assert {:ok, %{"request" => ^id}} = request(w, args)
    end

    test "is answered without waiting for the widgets", %{worker: w} do
      {:ok, %{"request" => id}} = request(w, Map.put(@append, "widget", "calories"))

      holder = hold_widgets_lock()
      again = Task.async(fn -> request(w, Map.put(@append, "widget", "calories")) end)
      result = Task.yield(again, 1000)
      release(holder)

      assert {:ok, {:ok, %{"request" => ^id}}} = result
    end
  end

  describe "15. malformed removals" do
    test "are refused, never raised", %{coordinator: c} do
      for series <- [[%{"name" => "daily", "from" => false}], [%{"name" => "daily", "to" => 3}]] do
        assert {:error, {:invalid_data, _}} = Widgets.remove_data("calories", [], series)
      end

      assert {:error, {:invalid_data, _}} = Widgets.remove_data("calories", %{"eaten" => 1}, [])
      assert {:error, {:invalid_data, _}} = Widgets.remove_data("calories", "eaten", [])

      {:ok, _} =
        call(c, "set_widget_data", %{
          "id" => "calories",
          "values" => %{"at" => "2026-12-12T10:00:00Z"}
        })

      assert {:ok, %{values: %{}}} = Widgets.remove_data("calories", ["at"], [])
      assert {:ok, %{values: %{}}} = Widgets.set_data("calories", %{"at" => nil})
    end
  end
end
