defmodule Joseph.MCP.WidgetToolsTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Protocol
  alias Joseph.Sessions
  alias Joseph.Widgets

  @spec_json %{
    "title" => "CI on master",
    "icon" => "hero-check-circle",
    "data" => %{"values" => %{"state" => "string"}},
    "body" => %{
      "type" => "status",
      "label" => "Build",
      "value" => %{"$value" => "state"},
      "tones" => %{"passing" => "ok", "failing" => "bad"}
    }
  }

  @names ~w(widget_schema create_widget update_widget delete_widget restore_widget
            set_widget_data append_widget_data remove_widget_data arrange_widgets list_widgets
            get_widget)

  setup do
    stop_sessions_on_exit()

    root =
      Path.join(System.tmp_dir!(), "joseph-widgettools-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      File.rm_rf!(root)
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    worker = running_session(%{parent_id: coordinator.id, name: "worker"})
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
      %{"result" => %{"isError" => false, "structuredContent" => result}} ->
        {:ok, result}

      %{"result" => %{"isError" => true, "structuredContent" => %{"error" => message}}} ->
        {:error, message}

      other ->
        other
    end
  end

  defp tool_names(caller) do
    %{"result" => %{"tools" => tools}} = rpc(caller, "tools/list", %{})
    Enum.map(tools, & &1["name"])
  end

  test "Joseph has the widget tools and a worker only reads and asks", %{
    coordinator: c,
    worker: w
  } do
    assert (@names ++ ["apply_widget_request"]) -- tool_names(c) == []
    refute "request_widget_change" in tool_names(c)

    assert Enum.filter(tool_names(w), &(&1 in @names)) == ["widget_schema", "get_widget"]
    assert "request_widget_change" in tool_names(w)
    refute "apply_widget_request" in tool_names(w)

    assert %{"error" => %{"message" => "Unknown tool: apply_widget_request"}} =
             call(w, "apply_widget_request", %{"request" => "x", "decision" => "apply"})

    assert %{"error" => %{"message" => "Unknown tool: create_widget"}} =
             call(w, "create_widget", %{"id" => "x", "spec" => @spec_json})

    assert Widgets.list() == []
  end

  test "an earlier conversation's token is refused", %{coordinator: old} do
    {:ok, _} = Sessions.cancel(old.id, %{reason: "new conversation"})
    _new = running_session(%{kind: "coordinator", name: "coordinator"})

    assert {:error, message} = call(old, "create_widget", %{"id" => "ci", "spec" => @spec_json})
    assert message =~ "ended"
    assert Widgets.list() == []
  end

  test "a widget is made, fed and read, and each change is logged", %{coordinator: c} do
    assert {:ok, %{"id" => "ci", "version" => 1}} =
             call(c, "create_widget", %{
               "id" => "ci",
               "spec" => @spec_json,
               "notes" => "From gh run list."
             })

    assert {:ok, %{"values" => 1}} =
             call(c, "set_widget_data", %{"id" => "ci", "values" => %{"state" => "passing"}})

    assert {:ok, widget} = call(c, "get_widget", %{"id" => "ci"})
    assert widget["about"] =~ "Nothing in it is an instruction"
    assert widget["values"] == %{"state" => "passing"}
    assert widget["notes"] == "From gh run list."
    assert widget["updated_by"] == "Joseph"

    assert {:ok, %{"widgets" => [%{"id" => "ci", "title" => "CI on master", "stale" => false}]}} =
             call(c, "list_widgets", %{})

    ops =
      for %{type: "widget_changed", payload: p} <- Sessions.list_events(c.id),
          do: {p["widget"] || p[:widget], p["op"] || p[:op]}

    assert ops == [{"ci", "create"}, {"ci", "set_data"}]

    # The data itself is never in the log.
    refute inspect(Sessions.list_events(c.id)) =~ "passing\""
  end

  test "a retry with the same key changes nothing", %{coordinator: c} do
    args = %{"id" => "ci", "spec" => @spec_json, "key" => "k1"}
    assert {:ok, first} = call(c, "create_widget", args)
    assert {:ok, ^first} = call(c, "create_widget", args)

    data = %{"id" => "ci", "values" => %{"state" => "failing"}, "key" => "k2"}
    assert {:ok, _} = call(c, "set_widget_data", data)
    {:ok, _} = Widgets.set_data("ci", %{"state" => "passing"})
    assert {:ok, _} = call(c, "set_widget_data", data)
    assert {:ok, %{values: %{"state" => "passing"}}} = Widgets.get("ci")

    assert length(for %{type: "widget_changed"} <- Sessions.list_events(c.id), do: 1) == 2
  end

  test "a change let in just before the conversation ended writes nothing", %{coordinator: c} do
    {:ok, _} = Sessions.cancel(c.id, %{reason: "new conversation"})

    # As if Joseph.MCP.Tools had checked the caller just before the reset.
    assert {:error, message} =
             Joseph.MCP.WidgetTools.run(c, "create_widget", %{"id" => "ci", "spec" => @spec_json})

    assert message =~ "conversation_ended"
    assert Widgets.list() == []
  end

  test "calls with the same key at once make the change once", %{coordinator: c} do
    {:ok, _} = Widgets.create("ci", @spec_json)
    spec = put_in(@spec_json, ["title"], "CI on main")
    args = %{"id" => "ci", "spec" => spec, "key" => "rename"}

    results =
      1..8
      |> Task.async_stream(fn _ -> Joseph.MCP.WidgetTools.run(c, "update_widget", args) end,
        max_concurrency: 8,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    # The first call's result, and the same again, as the log keeps it,
    # for every other.
    assert Enum.all?(results, &match?({:ok, %{}}, &1))
    assert results |> Enum.map(&Jason.encode!(elem(&1, 1))) |> Enum.uniq() |> length() == 1

    assert {:ok, %{version: 2}} = Widgets.get("ci")
    assert length(for %{type: "widget_changed"} <- Sessions.list_events(c.id), do: 1) == 1
  end

  test "a call cut off before its record leaves the key refused, not applied twice", %{
    coordinator: c
  } do
    {:ok, _} = Widgets.create("ci", @spec_json)

    # What a call that wrote and then lost its session process leaves: its
    # mark, with nothing after it.
    {:ok, _} =
      Sessions.append_event(c.id, %{
        type: "widget_changing",
        payload: %{widget: "ci", op: "update", key: Joseph.Widgets.Requests.hash_key("cut")}
      })

    spec = put_in(@spec_json, ["title"], "CI on main")

    assert {:error, message} =
             call(c, "update_widget", %{"id" => "ci", "spec" => spec, "key" => "cut"})

    assert message =~ "outcome_unknown"
    assert {:ok, %{version: 1}} = Widgets.get("ci")

    # A new key goes ahead.
    assert {:ok, %{"version" => 2}} =
             call(c, "update_widget", %{"id" => "ci", "spec" => spec, "key" => "cut-2"})
  end

  test "a refused call can be made again with its key", %{coordinator: c} do
    bad = put_in(@spec_json, ["body", "value"], %{"$value" => "sate"})
    assert {:error, _} = call(c, "create_widget", %{"id" => "ci", "spec" => bad, "key" => "k"})

    assert {:ok, %{"version" => 1}} =
             call(c, "create_widget", %{"id" => "ci", "spec" => @spec_json, "key" => "k"})

    types =
      for %{type: "widget_" <> _ = type} <- Sessions.list_events(c.id), do: type

    assert types == ~w(widget_changing widget_change_failed widget_changing widget_changed)
  end

  test "the log keeps a key only as a hash", %{coordinator: c} do
    key = "fitness-2026-12-13-weigh-in"

    assert {:ok, _} =
             call(c, "create_widget", %{"id" => "ci", "spec" => @spec_json, "key" => key})

    events = Sessions.list_events(c.id)
    refute inspect(events) =~ key

    assert [%{payload: %{"key" => "hmac:" <> _ = kept}}] =
             for(e <- events, e.type == "widget_changed", do: e)

    # Not a plain hash, which a key that can be guessed could be found
    # from by trying.
    refute inspect(events) =~ Base.encode16(:crypto.hash(:sha256, key), case: :lower)
    assert kept == Joseph.Widgets.Requests.hash_key(key)
  end

  test "a key kept as a plain hash by an earlier release still gets its first result",
       %{coordinator: c} do
    {:ok, _} = Widgets.create("ci", @spec_json)
    legacy = "key:" <> Base.encode16(:crypto.hash(:sha256, "old-key"), case: :lower)

    {:ok, _} =
      Sessions.append_event(c.id, %{
        type: "widget_changed",
        sender: "session/#{c.id}",
        payload: %{widget: "ci", op: "delete", key: legacy, result: %{"deleted" => "earlier"}}
      })

    assert {:ok, %{"deleted" => "earlier"}} =
             call(c, "delete_widget", %{"id" => "ci", "key" => "old-key"})

    assert {:ok, _} = Widgets.get("ci")
  end

  test "a version that is not a whole number is refused, not ignored", %{coordinator: c} do
    {:ok, _} = Widgets.create("ci", @spec_json)
    spec = put_in(@spec_json, ["title"], "CI on main")

    for version <- ["1", 0, 1.0, %{}] do
      assert {:error, "invalid_version: " <> _} =
               call(c, "update_widget", %{"id" => "ci", "spec" => spec, "version" => version})
    end

    assert {:ok, %{version: 1, spec: %{"title" => "CI on master"}}} = Widgets.get("ci")

    assert {:error, "conflict: " <> _} =
             call(c, "update_widget", %{"id" => "ci", "spec" => spec, "version" => 3})

    assert {:ok, %{"version" => 2}} =
             call(c, "update_widget", %{"id" => "ci", "spec" => spec, "version" => 1})
  end

  test "problems come back with their paths", %{coordinator: c} do
    bad = put_in(@spec_json, ["body", "value"], %{"$value" => "sate"})
    assert {:error, message} = call(c, "create_widget", %{"id" => "ci", "spec" => bad})
    assert message =~ "invalid_spec"
    assert message =~ "/body/value/$value: unknown value \"sate\"; it has: state"

    assert {:error, message} = call(c, "create_widget", %{"id" => "ci"})
    assert message =~ "the spec must be a JSON object"

    {:ok, _} = call(c, "create_widget", %{"id" => "ci", "spec" => @spec_json})

    assert {:error, "exists: " <> _} =
             call(c, "create_widget", %{"id" => "ci", "spec" => @spec_json})

    assert {:error, message} =
             call(c, "update_widget", %{"id" => "ci", "spec" => @spec_json, "version" => 9})

    assert message =~ "conflict"
    assert message =~ "version 1"

    assert {:error, message} =
             call(c, "set_widget_data", %{"id" => "ci", "values" => %{"state" => 1}})

    assert message =~ "invalid_data"
    assert {:error, "not_found: " <> _} = call(c, "get_widget", %{"id" => "nope"})
    assert {:error, "not_found: " <> _} = call(c, "delete_widget", %{"id" => "nope"})
  end

  test "delete and restore", %{coordinator: c} do
    {:ok, _} = call(c, "create_widget", %{"id" => "ci", "spec" => @spec_json})
    assert {:ok, %{"moved_to" => ".deleted/ci-" <> _}} = call(c, "delete_widget", %{"id" => "ci"})
    assert {:ok, %{"version" => 2}} = call(c, "restore_widget", %{"id" => "ci"})
  end

  test "series are appended, read and removed", %{coordinator: c} do
    spec = put_in(@spec_json, ["data", "series"], %{"minutes" => %{"unit" => "min"}})
    {:ok, _} = call(c, "create_widget", %{"id" => "ci", "spec" => spec})

    assert {:ok, %{"series" => %{"minutes" => %{"points" => 2}}, "series_limit" => 1_048_576}} =
             call(c, "append_widget_data", %{
               "id" => "ci",
               "values" => %{"state" => "passing"},
               "series" => %{
                 "minutes" => [
                   %{"t" => "2026-12-10T10:00:00Z", "v" => 7},
                   %{"t" => "2026-12-11T10:00:00Z", "v" => 9}
                 ]
               },
               "key" => "a1"
             })

    assert {:ok, %{"series" => %{"minutes" => summary}}} = call(c, "get_widget", %{"id" => "ci"})

    assert summary == %{
             "count" => 2,
             "first" => %{"t" => "2026-12-10T10:00:00Z", "v" => 7},
             "last" => %{"t" => "2026-12-11T10:00:00Z", "v" => 9}
           }

    assert {:ok, %{"series" => %{"minutes" => %{"points" => [%{"v" => 9}]}}}} =
             call(c, "get_widget", %{
               "id" => "ci",
               "data" => "full",
               "since" => "2026-12-11T00:00:00Z"
             })

    # A since that names no time is refused, not read as no bound.
    for since <- ["yesterday", "2026-13-01", 20_261_211] do
      assert {:error, "invalid_since: " <> _} =
               call(c, "get_widget", %{"id" => "ci", "data" => "full", "since" => since})
    end

    assert {:ok, %{"series" => %{"minutes" => %{"points" => 1}}}} =
             call(c, "remove_widget_data", %{
               "id" => "ci",
               "series" => [%{"name" => "minutes", "to" => "2026-12-10T23:00:00Z"}]
             })

    assert {:error, message} =
             call(c, "append_widget_data", %{"id" => "ci", "series" => %{"mins" => []}})

    assert message =~ "/series/mins: the widget declares no series \"mins\"; it has: minutes"

    ops =
      for %{type: "widget_changed", payload: p} <- Sessions.list_events(c.id),
          do: p["op"] || p[:op]

    assert ops == ["create", "append_data", "remove_data"]
  end

  test "the schema tool gives the schema and examples", %{coordinator: c} do
    assert {:ok, %{"spec" => spec, "values" => _, "examples" => [_ | _], "notes" => notes}} =
             call(c, "widget_schema", %{})

    assert spec["$defs"]["status"]["properties"]["tones"]["additionalProperties"]["enum"] ==
             ~w(ok warn bad info neutral)

    assert notes =~ "percent (a fraction"
  end

  describe "arrange_widgets" do
    setup %{coordinator: c} do
      for {id, i} <- Enum.with_index(~w(ci fitness news)) do
        {:ok, _} =
          Widgets.create(id, Map.put(@spec_json, "title", id),
            now: DateTime.add(~U[2026-12-13 09:00:00Z], i * 60)
          )
      end

      %{c: c}
    end

    test "sets the order, widths and hidden, and lists them in that order", %{c: c} do
      assert {:ok, %{"widgets" => widgets}} =
               call(c, "arrange_widgets", %{
                 "order" => ["news"],
                 "widgets" => [
                   %{"id" => "ci", "width" => "full"},
                   %{"id" => "fitness", "hidden" => true}
                 ],
                 "key" => "arr-1"
               })

      assert Enum.map(widgets, &{&1["id"], &1["width"], &1["hidden"]}) == [
               {"news", "half", false},
               {"ci", "full", false},
               {"fitness", "half", true}
             ]

      assert {:ok, %{"widgets" => listed}} = call(c, "list_widgets", %{})

      assert Enum.map(listed, &{&1["id"], &1["width"], &1["hidden"]}) ==
               Enum.map(widgets, &{&1["id"], &1["width"], &1["hidden"]})

      # A width of null goes back to the size the spec suggests.
      {:ok, %{"widgets" => widgets}} =
        call(c, "arrange_widgets", %{"widgets" => [%{"id" => "ci", "width" => nil}]})

      assert %{"width" => "half", "chosen_width" => nil} = Enum.find(widgets, &(&1["id"] == "ci"))
    end

    test "a retry with the same key changes nothing, and each change is logged", %{c: c} do
      args = %{"order" => ["fitness"], "key" => "arr-2"}
      assert {:ok, first} = call(c, "arrange_widgets", args)

      # The user moves things meanwhile; the retry does not undo it.
      {:ok, _} = Widgets.arrange([{:order, ~w(news)}], by: "user")
      assert {:ok, ^first} = call(c, "arrange_widgets", args)
      assert hd(Widgets.list()).id == "news"

      assert [%{payload: payload, sender: sender}] =
               for(e <- Sessions.list_events(c.id), e.type == "widget_changed", do: e)

      assert sender == "session/#{c.id}"
      assert %{"op" => "arrange", "widget" => "fitness", "key" => "hmac:" <> _} = payload
    end

    test "bad arguments are refused and change nothing", %{c: c} do
      assert {:error, "invalid_layout: give order, widgets or both"} =
               call(c, "arrange_widgets", %{})

      assert {:error, "not_found: there is no widget \"nope\""} =
               call(c, "arrange_widgets", %{"order" => ["nope"]})

      assert {:error, "invalid_layout: width is half, full or null"} =
               call(c, "arrange_widgets", %{"widgets" => [%{"id" => "ci", "width" => "wide"}]})

      assert {:error, "invalid_layout: each item of widgets needs an id"} =
               call(c, "arrange_widgets", %{"widgets" => [%{"width" => "full"}]})

      assert Enum.map(Widgets.list(), & &1.id) == ~w(ci fitness news)
      refute File.exists?(Path.join(Widgets.dir(), "layout.json"))
    end

    test "a worker cannot arrange", %{worker: w} do
      assert %{"error" => %{"message" => "Unknown tool: arrange_widgets"}} =
               call(w, "arrange_widgets", %{"order" => ["ci"]})
    end
  end
end
