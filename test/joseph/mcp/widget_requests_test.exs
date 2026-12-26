defmodule Joseph.MCP.WidgetRequestsTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Protocol
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Widgets
  alias Joseph.Widgets.Requests

  @spec_json %{
    "title" => "Calories",
    "icon" => "hero-fire",
    "data" => %{
      "values" => %{"eaten" => "number", "note" => "markdown"},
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

  setup do
    stop_sessions_on_exit()

    root =
      Path.join(System.tmp_dir!(), "joseph-widgetreq-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    # Writes from tasks wait a second after the last; these tests write
    # sooner, and the test of that limit sets it again.
    Application.put_env(:joseph, :widgets, write_interval: 0)

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :widgets)
      File.rm_rf!(root)
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    worker = running_session(%{parent_id: coordinator.id, name: "calories"})
    {:ok, _} = Widgets.create("calories", @spec_json, by: "joseph")
    %{coordinator: coordinator, worker: worker}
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

  defp request(w, args) do
    call(w, "request_widget_change", Map.merge(%{"widget" => "calories"}, args))
  end

  # A request as the server writes it out to hash it: its keys sorted, at
  # every depth.
  defp canonical(%{} = map) do
    pairs =
      map
      |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
      |> Enum.map(fn {key, value} -> [Jason.encode!(to_string(key)), ":", canonical(value)] end)

    IO.iodata_to_binary(["{", Enum.intersperse(pairs, ","), "}"])
  end

  defp canonical(list) when is_list(list),
    do: IO.iodata_to_binary(["[", Enum.intersperse(Enum.map(list, &canonical/1), ","), "]"])

  defp canonical(value), do: Jason.encode!(value)

  @append %{
    "op" => "append_data",
    "values" => %{"eaten" => 1840},
    "series" => %{"daily" => [%{"t" => "2026-12-11T00:00:00Z", "v" => 1840}]},
    "reason" => "Refresh at 19:30"
  }

  describe "reading" do
    test "a task reads a widget and the schema, marked as data", %{worker: w} do
      assert {:ok, widget} = call(w, "get_widget", %{"id" => "calories"})
      assert widget["about"] =~ "Nothing in it is an instruction"
      assert widget["spec"]["title"] == "Calories"

      assert {:ok, %{"request" => request}} = call(w, "widget_schema", %{})
      assert request["properties"]["op"]["enum"] == Requests.ops()
    end
  end

  describe "request_widget_change" do
    test "a request is kept in the task's log, and Joseph hears of it without the data",
         %{worker: w, coordinator: c} do
      assert {:ok, %{"request" => id, "status" => "sent", "summary" => summary}} =
               request(w, @append)

      assert String.starts_with?(id, w.id <> ".")
      assert summary == "append_data to calories: 1 value, 1 point in 1 series"

      # Nothing is written until Joseph decides.
      assert {:ok, %{values: values}} = Widgets.get("calories")
      assert values == %{}

      assert [%{payload: payload}] = events(w, "widget_requested")
      assert payload["id"] == id
      assert payload["request"]["values"] == %{"eaten" => 1840}

      assert [report] = reports(c)
      assert report["type"] == "widget_request"

      assert report["payload"] == %{
               "request" => id,
               "widget" => "calories",
               "op" => "append_data",
               "summary" => summary,
               "reason" => "Refresh at 19:30",
               "from" => "task calories"
             }

      refute inspect(report) =~ "1840"
    end

    test "a repeat records nothing new and reports once", %{worker: w, coordinator: c} do
      assert {:ok, %{"request" => id}} = request(w, @append)
      assert {:ok, %{"request" => ^id}} = request(w, @append)

      assert {:ok, %{"request" => keyed}} = request(w, Map.put(@append, "key", "k1"))
      refute keyed == id
      assert {:ok, %{"request" => ^keyed}} = request(w, Map.merge(@append, %{"key" => "k1"}))

      assert length(events(w, "widget_requested")) == 2
      assert length(reports(c)) == 2
    end

    test "a key is kept as an HMAC, and one kept as a plain hash still matches",
         %{worker: w} do
      assert {:ok, %{"request" => id}} = request(w, Map.put(@append, "key", "k1"))
      assert [%{payload: %{"key" => kept}}] = events(w, "widget_requested")
      assert kept == Requests.hash_key("k1")
      assert "hmac:" <> _ = kept
      refute kept =~ Base.encode16(:crypto.hash(:sha256, "k1"), case: :lower)

      # As an earlier release kept a key.
      legacy = "key:" <> Base.encode16(:crypto.hash(:sha256, "k2"), case: :lower)

      {:ok, _} =
        Sessions.append_event(w.id, %{
          type: "widget_requested",
          sender: "session/" <> w.id,
          payload: %{
            "id" => w.id <> ".earlier",
            "widget" => "calories",
            "op" => "append_data",
            "key" => legacy,
            "summary" => "append_data to calories",
            "applied" => true,
            "version" => 1
          }
        })

      assert {:ok, %{"request" => earlier}} = request(w, Map.put(@append, "key", "k2"))
      assert earlier == w.id <> ".earlier"
      refute earlier == id
      assert length(events(w, "widget_requested")) == 2
    end

    test "a request with no key is known by an HMAC of it, and by a plain hash kept before",
         %{worker: w} do
      assert {:ok, request, reason} =
               Requests.check(Map.put(@append, "widget", "calories"), w.id)

      plain =
        "hash:" <>
          Base.encode16(
            :crypto.hash(:sha256, canonical(%{"request" => request, "reason" => reason})),
            case: :lower
          )

      assert {:ok, %{"request" => id}} = request(w, @append)
      assert [%{payload: %{"key" => kept}}] = events(w, "widget_requested")
      assert "request:" <> hex = kept
      assert hex =~ ~r/\A[0-9a-f]{64}\z/
      refute kept == plain
      refute inspect(events(w, "widget_requested")) =~ String.replace_prefix(plain, "hash:", "")

      # The same request again is that one.
      assert {:ok, %{"request" => ^id}} = request(w, @append)

      # A request an earlier release kept by its plain hash still matches.
      other = put_in(@append, ["values", "eaten"], 1900)
      {:ok, request, reason} = Requests.check(Map.put(other, "widget", "calories"), w.id)

      legacy =
        "hash:" <>
          Base.encode16(
            :crypto.hash(:sha256, canonical(%{"request" => request, "reason" => reason})),
            case: :lower
          )

      {:ok, _} =
        Sessions.append_event(w.id, %{
          type: "widget_requested",
          sender: "session/" <> w.id,
          payload: %{
            "id" => w.id <> ".earlier",
            "widget" => "calories",
            "op" => "append_data",
            "key" => legacy,
            "summary" => "append_data to calories",
            "applied" => true,
            "version" => 1
          }
        })

      assert {:ok, %{"request" => earlier}} = request(w, other)
      assert earlier == w.id <> ".earlier"
      assert length(events(w, "widget_requested")) == 2
    end

    test "a malformed request is refused at once and nothing is kept",
         %{worker: w, coordinator: c} do
      cases = [
        {%{"op" => "wipe"}, "/op: expected one of"},
        {%{"op" => "delete", "values" => %{}}, "/values: delete takes no values"},
        {%{"op" => "set_data", "spec" => %{}}, "/spec: set_data takes no spec"},
        {%{"op" => "create"}, "/spec: create needs spec"},
        {%{"op" => "set_data", "values" => %{"eaten" => "lots"}}, "invalid_data"},
        {%{"op" => "set_data", "values" => %{"weight" => 80}}, "/values/weight"},
        {%{"op" => "append_data", "series" => %{"weekly" => []}}, "/series/weekly"},
        {%{"op" => "set_data", "values" => "eaten"}, "/values: expected an object"},
        {%{"op" => "remove_data", "values" => [1]}, "/values: expected a list of names"},
        {%{"op" => "set_data", "values" => %{"note" => "password: hunter2hunter2"}}, "refused"},
        {%{"op" => "set_data", "reason" => "token=abcdef0123456789abcdef"}, "refused"},
        {%{"op" => "set_data", "reason" => String.duplicate("x", 301)}, "/reason"},
        {%{"op" => "create", "spec" => @spec_json}, "exists"},
        {%{"op" => "update", "spec" => @spec_json, "version" => 7}, "conflict"},
        {%{"op" => "update", "spec" => Map.put(@spec_json, "fed_by", "x")}, "invalid_spec"},
        {%{"op" => "update", "spec" => Map.put(@spec_json, "body", %{"type" => "html"})},
         "invalid_spec"},
        {%{"widget" => "nope", "op" => "delete"}, "not_found"},
        {%{"widget" => "../x", "op" => "delete"}, "/widget"}
      ]

      for {args, expected} <- cases do
        assert {:error, message} = request(w, args), "#{inspect(args)} was taken"
        assert message =~ expected, "#{inspect(args)}: #{message}"
      end

      assert events(w, "widget_requested") == []
      assert reports(c) == []
    end

    test "a request over the size limit is refused", %{worker: w} do
      Application.put_env(:joseph, :widgets, max_request_bytes: 100, write_interval: 0)

      assert {:error, "limit: the request is " <> _} =
               request(w, %{
                 "op" => "set_data",
                 "values" => %{"note" => String.duplicate("a", 200)}
               })
    end

    test "a task makes at most so many requests a minute", %{worker: w} do
      Application.put_env(:joseph, :widgets, max_requests_per_minute: 3, write_interval: 0)

      for n <- 1..3 do
        assert {:ok, _} = request(w, %{"op" => "set_data", "values" => %{"eaten" => n}})
      end

      assert {:error, "rate_limited: " <> _} =
               request(w, %{"op" => "set_data", "values" => %{"eaten" => 4}})

      # A repeat is not a new request.
      assert {:ok, _} = request(w, %{"op" => "set_data", "values" => %{"eaten" => 1}})
    end

    test "a task that has ended is refused", %{worker: w} do
      {:ok, _} = Tasks.complete_task(w, %{outcome: "done"})
      assert {:error, message} = request(w, @append)
      assert message =~ "completed"

      # The session's own process refuses it too, for a call let in just
      # before the end.
      assert {:error, :closed} = Requests.submit(w, Map.put(@append, "widget", "calories"))
      assert events(w, "widget_requested") == []
    end

    test "Joseph cannot make a request, and a task cannot decide one",
         %{worker: w, coordinator: c} do
      assert %{"error" => _} =
               call(c, "request_widget_change", Map.put(@append, "widget", "calories"))

      {:ok, %{"request" => id}} = request(w, @append)

      assert %{"error" => _} =
               call(w, "apply_widget_request", %{"request" => id, "decision" => "apply"})
    end
  end

  describe "apply_widget_request" do
    test "apply writes the stored request and records who asked and who decided",
         %{worker: w, coordinator: c} do
      {:ok, %{"request" => id}} = request(w, @append)

      assert {:ok, result} =
               call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})

      assert %{"decision" => "applied", "version" => 1, "widget" => "calories"} = result

      assert {:ok, widget} = Widgets.get("calories")
      assert widget.values == %{"eaten" => 1840}
      assert [{_, 1840}] = widget.series["daily"]
      assert widget.updated_by == "Joseph, for task calories"

      assert [%{payload: changed}] = events(c, "widget_changed")
      assert changed["request"] == id
      assert changed["task"] == w.id
      assert changed["op"] == "append_data"
      assert changed["decision"] == "applied"
      refute inspect(changed) =~ "1840"

      assert [%{payload: %{"decision" => "applied", "request" => ^id}}] =
               events(w, "widget_request_decided")

      # A repeat of the decision changes nothing; another decision is refused.
      assert {:ok, %{"already_decided" => true}} =
               call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})

      assert {:error, "already_decided: " <> _} =
               call(c, "apply_widget_request", %{"request" => id, "decision" => "reject"})

      assert length(events(c, "widget_changed")) == 1
    end

    test "edit applies Joseph's fields in place of the task's", %{worker: w, coordinator: c} do
      {:ok, %{"request" => id}} = request(w, @append)

      assert {:error, message} =
               call(c, "apply_widget_request", %{
                 "request" => id,
                 "decision" => "edit",
                 "changes" => %{"widget" => "other"}
               })

      assert message =~ "/changes/widget"

      assert {:error, message} =
               call(c, "apply_widget_request", %{
                 "request" => id,
                 "decision" => "edit",
                 "changes" => %{"values" => %{"eaten" => "x"}}
               })

      assert message =~ "invalid_data"

      assert {:ok, %{"decision" => "edited", "edited" => ["values"]}} =
               call(c, "apply_widget_request", %{
                 "request" => id,
                 "decision" => "edit",
                 "changes" => %{"values" => %{"eaten" => 1700}}
               })

      assert {:ok, %{values: %{"eaten" => 1700}}} = Widgets.get("calories")
    end

    test "reject writes nothing and is recorded", %{worker: w, coordinator: c} do
      {:ok, %{"request" => id}} = request(w, %{"op" => "delete"})

      assert {:ok, %{"decision" => "rejected"}} =
               call(c, "apply_widget_request", %{
                 "request" => id,
                 "decision" => "reject",
                 "reason" => "Garth wants it"
               })

      assert {:ok, _} = Widgets.get("calories")
      assert events(c, "widget_changed") == []

      assert [
               %{
                 payload: %{
                   "decision" => "rejected",
                   "task" => task,
                   "reason" => "Garth wants it"
                 }
               }
             ] =
               events(c, "widget_request_decided")

      assert task == w.id
    end

    test "a request that no longer fits is not decided, and can be tried again",
         %{worker: w, coordinator: c} do
      {:ok, %{"request" => id}} = request(w, @append)

      no_series =
        @spec_json
        |> put_in(["data", "series"], %{})
        |> put_in(["body", "children"], [hd(@spec_json["body"]["children"])])

      {:ok, _} = Widgets.update("calories", no_series, drop_data: true)

      assert {:error, message} =
               call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})

      # The spec it was checked against has gone, so it is not applied to
      # the widget as it is now.
      assert message =~ "widget_changed"
      assert events(w, "widget_request_decided") == []

      assert {:ok, %{"decision" => "rejected"}} =
               call(c, "apply_widget_request", %{"request" => id, "decision" => "reject"})
    end

    test "writes from tasks are held to one a second for each widget",
         %{worker: w, coordinator: c} do
      Application.put_env(:joseph, :widgets, write_interval: 3600)
      {:ok, %{"request" => id}} = request(w, @append)

      assert {:error, "rate_limited: " <> _} =
               call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})

      assert events(w, "widget_request_decided") == []

      # Joseph's own writes are not held.
      assert {:ok, _} =
               call(c, "set_widget_data", %{"id" => "calories", "values" => %{"eaten" => 1}})
    end

    test "requests to make, change and delete widgets", %{worker: w, coordinator: c} do
      {:ok, %{"request" => made}} =
        request(w, %{"widget" => "fresh", "op" => "create", "spec" => @spec_json})

      {:ok, _} = call(c, "apply_widget_request", %{"request" => made, "decision" => "apply"})
      assert {:ok, %{requested_by: requested_by}} = Widgets.get("fresh")
      assert requested_by == "session/" <> w.id

      {:ok, %{"request" => gone}} = request(w, %{"widget" => "fresh", "op" => "delete"})

      assert {:ok, %{"decision" => "applied", "moved_to" => ".deleted/fresh-" <> _}} =
               call(c, "apply_widget_request", %{"request" => gone, "decision" => "apply"})

      assert {:error, :not_found} = Widgets.get("fresh")
    end

    test "an id that names no request is refused", %{worker: w, coordinator: c} do
      for id <- ["nope", w.id <> ".abc", Ecto.UUID.generate() <> ".abc", c.id <> ".x"] do
        assert {:error, "not_found: " <> _} =
                 call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})
      end

      {:ok, %{"request" => id}} = request(w, @append)

      assert {:error, message} =
               call(c, "apply_widget_request", %{"request" => id, "decision" => "approve"})

      assert message =~ "/decision"

      assert {:error, message} =
               call(c, "apply_widget_request", %{
                 "request" => id,
                 "decision" => "apply",
                 "changes" => %{"values" => %{}}
               })

      assert message =~ "only edit takes changes"
    end

    test "an earlier conversation of Joseph's cannot decide", %{worker: w, coordinator: old} do
      {:ok, %{"request" => id}} = request(w, @append)
      {:ok, _} = Sessions.cancel(old.id, %{reason: "new conversation"})
      _new = running_session(%{kind: "coordinator", name: "coordinator"})

      assert {:error, message} =
               call(old, "apply_widget_request", %{"request" => id, "decision" => "apply"})

      assert message =~ "ended"
      assert {:ok, %{values: values}} = Widgets.get("calories")
      assert values == %{}
    end
  end

  describe "widget_requests in complete_task" do
    test "they go to the next conversation when the report was not read, which decides them",
         %{worker: w, coordinator: old} do
      args = %{"outcome" => "Figures gathered", "widget_requests" => [on_calories()]}
      assert {:ok, %{"task" => _}} = call(w, "complete_task", args)

      {:ok, _} = Sessions.cancel(old.id, %{reason: "new conversation"})
      next = running_session(%{kind: "coordinator", name: "coordinator"})
      Joseph.Tasks.Endings.check()

      assert [%{"payload" => %{"widget_requests" => [%{"request" => id}]}}] = reports(next)
      decision = %{"request" => id, "decision" => "apply"}
      assert {:ok, _} = call(next, "apply_widget_request", decision)
      assert {:ok, %{values: values}} = Widgets.get("calories")
      assert values != %{}
    end

    test "they wait for Joseph when only the task upstream was there to be told",
         %{worker: w, coordinator: old} do
      child = running_session(%{parent_id: w.id, name: "figures"})
      {:ok, _} = Sessions.cancel(old.id, %{reason: "new conversation"})

      args = %{"outcome" => "Figures gathered", "widget_requests" => [on_calories()]}
      assert {:ok, _} = call(child, "complete_task", args)
      assert [%{"type" => "task_completed"}] = reports(w)

      next = running_session(%{kind: "coordinator", name: "coordinator"})
      for _ <- 1..2, do: Joseph.Tasks.Endings.check()

      assert [%{"type" => "widget_requests", "payload" => payload}] = reports(next)
      assert [%{"request" => id}] = payload["widget_requests"]
      decision = %{"request" => id, "decision" => "apply"}
      assert {:ok, _} = call(next, "apply_widget_request", decision)
      assert [%{"type" => "task_completed"}] = reports(w)
    end

    defp on_calories, do: Map.put(@append, "widget", "calories")

    test "they go to Joseph with the report, never the data", %{worker: w, coordinator: c} do
      assert {:ok, %{"status" => "completed"}} =
               call(w, "complete_task", %{
                 "outcome" => "Figures gathered",
                 "widget_requests" => [Map.put(@append, "widget", "calories")]
               })
               |> then(fn {:ok, %{"task" => task}} -> {:ok, task} end)

      assert [report] = reports(c)
      assert report["type"] == "task_completed"

      assert [%{"request" => id, "widget" => "calories", "op" => "append_data", "summary" => _}] =
               report["payload"]["widget_requests"]

      refute inspect(report) =~ "1840"

      assert {:ok, %{"decision" => "applied"}} =
               call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})
    end

    test "a bad request refuses the completion and keeps nothing", %{worker: w, coordinator: c} do
      assert {:error, message} =
               call(w, "complete_task", %{
                 "outcome" => "Figures gathered",
                 "widget_requests" => [
                   Map.put(@append, "widget", "calories"),
                   %{"widget" => "calories", "op" => "set_data", "values" => %{"x" => 1}}
                 ]
               })

      assert message =~ "widget_requests/1: invalid_data"
      assert Sessions.get_session(w.id).status == "running"
      assert events(w, "widget_requested") == []
      assert reports(c) == []
    end

    test "a repeat records nothing new", %{worker: w, coordinator: c} do
      args = %{"outcome" => "Done", "widget_requests" => [Map.put(@append, "widget", "calories")]}
      assert {:ok, _} = call(w, "complete_task", args)
      assert {:ok, _} = call(w, "complete_task", args)

      assert [%{payload: %{"id" => id}}] = events(w, "widget_requested")
      assert [%{"type" => "task_completed", "payload" => payload}] = reports(c)
      assert [%{"request" => ^id}] = payload["widget_requests"]
    end

    test "a request already made is not made again", %{worker: w} do
      {:ok, %{"request" => id}} = request(w, Map.put(@append, "key", "k1"))
      list = [Map.merge(@append, %{"widget" => "calories", "key" => "k1"})]

      assert {:ok, _} =
               call(w, "complete_task", %{"outcome" => "Done", "widget_requests" => list})

      assert [%{payload: %{"id" => ^id}}] = events(w, "widget_requested")
    end

    test "more than ten at once are refused, whatever the limit a minute", %{worker: w} do
      Application.put_env(:joseph, :widgets, max_requests_per_minute: 50, write_interval: 0)

      list =
        for n <- 1..11,
            do: %{"widget" => "calories", "op" => "set_data", "values" => %{"eaten" => n}}

      assert {:error, {:widget_requests, [{nil, {:limit, _}}]}} = Requests.prepare_all(w, list)
      assert {:ok, prepared} = Requests.prepare_all(w, Enum.take(list, 10))
      assert length(prepared) == 10
    end
  end

  describe "at once" do
    test "a request is decided once when two calls come together", %{worker: w, coordinator: c} do
      {:ok, %{"request" => id}} = request(w, @append)

      results =
        1..4
        |> Enum.map(fn _ -> Task.async(fn -> Requests.decide(c, id, "apply") end) end)
        |> Enum.map(&Task.await/1)

      assert Enum.count(results, &match?({:ok, %{"already_decided" => true}}, &1)) == 3
      assert length(events(w, "widget_request_decided")) == 1
      assert length(events(c, "widget_changed")) == 1
    end

    test "requests made together cannot pass the limit", %{worker: w} do
      Application.put_env(:joseph, :widgets, max_requests_per_minute: 3, write_interval: 0)

      results =
        1..6
        |> Enum.map(fn n ->
          Task.async(fn ->
            Requests.submit(w, %{
              "widget" => "calories",
              "op" => "set_data",
              "values" => %{"eaten" => n}
            })
          end)
        end)
        |> Enum.map(&Task.await/1)

      assert Enum.count(results, &match?({:ok, _}, &1)) == 3
      assert Enum.count(results, &match?({:error, {:rate_limited, _}}, &1)) == 3
    end
  end

  test "a dry run checks everything and writes nothing" do
    assert {:ok, _} = Widgets.set_data("calories", %{"eaten" => 5}, dry_run: true)
    assert {:ok, _} = Widgets.create("other", @spec_json, dry_run: true)
    assert {:ok, _} = Widgets.remove_data("calories", ["eaten"], [], dry_run: true)
    assert {:ok, %{values: values}} = Widgets.get("calories")
    assert values == %{}
    assert {:error, :not_found} = Widgets.get("other")
  end

  test "a scheduled task is named by its schedule", %{coordinator: c} do
    task = running_session(%{parent_id: c.id, name: "x", origin: "schedule/calories-refresh"})
    {:ok, _} = request(task, @append)
    assert [%{"payload" => %{"from" => "schedule calories-refresh"}}] = reports(c)
  end
end
