defmodule Joseph.MCP.WidgetImageToolsTest do
  use Joseph.DataCase

  import Joseph.ImageFixtures
  import Joseph.SessionHelpers

  alias Joseph.Files
  alias Joseph.MCP.Protocol
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Schedules
  alias Joseph.Schedules.State
  alias Joseph.Sessions
  alias Joseph.Widgets
  alias Joseph.Widgets.Requests

  import Ecto.Query, only: [from: 2]

  @spec_json %{
    "title" => "Radar",
    "data" => %{"values" => %{"radar" => "string"}},
    "body" => %{
      "type" => "image",
      "source" => %{"$value" => "radar"},
      "alt" => "Rain radar map"
    }
  }

  setup do
    stop_sessions_on_exit()
    Schedules.reload()

    root =
      Path.join(System.tmp_dir!(), "joseph-widgetimgt-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))
    Application.put_env(:joseph, :widgets, write_interval: 0)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    worker = running_session(%{parent_id: coordinator.id, name: "radar"})
    other = running_session(%{parent_id: coordinator.id, name: "other"})
    File.write!(Path.join(Files.dir(worker.id), "radar.png"), png(8, 6))
    File.write!(Path.join(Files.dir(worker.id), "logo.png"), svg())
    File.write!(Path.join(Files.dir(other.id), "theirs.png"), png(3, 3))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :widgets)
      File.rm_rf!(root)
      File.rm_rf!(Paths.get(:vault))
      Files.remove(worker.id)
      Files.remove(other.id)
      Schedules.reload()
    end)

    {:ok, _} = Widgets.create("radar", @spec_json, by: "joseph")
    %{coordinator: coordinator, worker: worker, other: other, dir: Path.join(root, "widgets")}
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

  test "Joseph sets an image from a task's files area, and get_widget describes it",
       %{coordinator: c, worker: w, dir: dir} do
    assert {:ok, result} =
             call(c, "set_widget_data", %{
               "id" => "radar",
               "values" => %{"radar" => "radar.png"},
               "images" => %{"radar.png" => Files.url(w.id, "radar.png")}
             })

    assert result["images"]["radar.png"] == %{
             "type" => "image/png",
             "bytes" => byte_size(png(8, 6)),
             "width" => 8,
             "height" => 6
           }

    assert result["images_limit"] == 10
    assert File.read!(Path.join(dir, "radar/images/radar.png")) == png(8, 6)

    assert {:ok, widget} = call(c, "get_widget", %{"id" => "radar"})
    assert widget["images"]["radar.png"]["width"] == 8

    # The event in Joseph's log holds no bytes.
    [event] = for %{type: "widget_changed"} = e <- Sessions.list_events(c.id), do: e
    refute Jason.encode!(event.payload) =~ "PNG"
  end

  test "an SVG, or an address elsewhere, comes back with its path", %{coordinator: c, worker: w} do
    assert {:error, message} =
             call(c, "set_widget_data", %{
               "id" => "radar",
               "images" => %{
                 "logo.png" => "/files/#{w.id}/logo.png",
                 "far.png" => "https://example.com/far.png"
               }
             })

    assert message =~ "invalid_data"
    assert message =~ "/images/logo.png"
    assert message =~ "SVG"
    assert message =~ "/images/far.png"
    assert message =~ "nothing is fetched"
  end

  test "a task asks for an image from its own files area, and Joseph applies it",
       %{coordinator: c, worker: w, dir: dir} do
    assert {:ok, %{"request" => id, "summary" => summary}} =
             call(w, "request_widget_change", %{
               "widget" => "radar",
               "op" => "set_data",
               "values" => %{"radar" => "radar.png"},
               "images" => %{"radar.png" => "radar.png"}
             })

    assert summary == "set_data on radar: 1 value, 1 image"
    refute File.exists?(Path.join(dir, "radar/images/radar.png"))

    assert {:ok, %{"decision" => "applied"}} =
             call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})

    assert File.read!(Path.join(dir, "radar/images/radar.png")) == png(8, 6)
  end

  test "a task cannot name another task's files, nor an SVG", %{worker: w, other: o} do
    assert {:error, message} =
             call(w, "request_widget_change", %{
               "widget" => "radar",
               "op" => "set_data",
               "images" => %{"theirs.png" => "/files/#{o.id}/theirs.png"}
             })

    assert message =~ "its own files area"

    assert {:error, message} =
             call(w, "request_widget_change", %{
               "widget" => "radar",
               "op" => "append_data",
               "images" => %{"logo.png" => "logo.png"}
             })

    assert message =~ "SVG"

    assert {:error, message} =
             call(w, "request_widget_change", %{
               "widget" => "radar",
               "op" => "set_data",
               "images" => %{"a.png" => 42}
             })

    assert message =~ "/images"
  end

  test "a request for an image whose file has gone fails when applied, and can be retried",
       %{coordinator: c, worker: w} do
    {:ok, %{"request" => id}} =
      call(w, "request_widget_change", %{
        "widget" => "radar",
        "op" => "set_data",
        "images" => %{"radar.png" => "radar.png"}
      })

    File.rm!(Path.join(Files.dir(w.id), "radar.png"))

    assert {:error, message} =
             call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})

    assert message =~ "no such file"
  end

  test "Joseph applies the picture the task sent, not one put in its place since",
       %{coordinator: c, worker: w, dir: dir} do
    {:ok, %{"request" => id}} =
      call(w, "request_widget_change", %{
        "widget" => "radar",
        "op" => "set_data",
        "images" => %{"radar.png" => "radar.png"}
      })

    # The pin is kept with the request, out of what others see of it.
    [event] = for %{type: "widget_requested"} = e <- Sessions.list_events(w.id), do: e
    assert event.payload["pins"] == %{"radar.png" => Joseph.Widgets.Images.digest(png(8, 6))}
    refute Map.has_key?(Joseph.Widgets.Requests.public_payload(event.payload), "pins")

    File.write!(Path.join(Files.dir(w.id), "radar.png"), png(9, 6))

    assert {:error, message} =
             call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})

    assert message =~ "has changed since the request was made"
    refute File.exists?(Path.join(dir, "radar/images/radar.png"))

    # The task's own file back as it was, the request applies.
    File.write!(Path.join(Files.dir(w.id), "radar.png"), png(8, 6))

    assert {:ok, %{"decision" => "applied"}} =
             call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})

    assert File.read!(Path.join(dir, "radar/images/radar.png")) == png(8, 6)
  end

  test "a request kept with no pins for its pictures is refused, not applied unpinned",
       %{coordinator: c, worker: w, dir: dir} do
    {:ok, %{"request" => id}} =
      call(w, "request_widget_change", %{
        "widget" => "radar",
        "op" => "set_data",
        "images" => %{"radar.png" => "radar.png"}
      })

    # As one kept by an earlier release would be.
    [event] = for %{type: "widget_requested"} = e <- Sessions.list_events(w.id), do: e

    Repo.update_all(
      from(e in Joseph.Sessions.Event,
        where: e.session_id == ^event.session_id and e.seq == ^event.seq
      ),
      set: [payload: Map.delete(event.payload, "pins")]
    )

    assert {:error, message} =
             call(c, "apply_widget_request", %{"request" => id, "decision" => "apply"})

    assert message =~ "pinned"
    refute File.exists?(Path.join(dir, "radar/images/radar.png"))
  end

  test "a widget's feeder sets its image at once", %{coordinator: c, dir: dir} do
    {:ok, _} =
      Schedules.write("radar-refresh", "---\nwhen: \"0 * * * *\"\n---\nDraw the radar.\n")

    {:ok, _} =
      call(c, "update_widget", %{
        "id" => "radar",
        "spec" => @spec_json,
        "fed_by" => "radar-refresh"
      })

    feeder =
      running_session(%{parent_id: c.id, name: "radar-refresh", origin: "schedule/radar-refresh"})

    # As the scheduler records the run, with the version that started it.
    Repo.insert!(%State{
      id: "radar-refresh",
      last_session_id: feeder.id,
      last_session_version: Schedules.get("radar-refresh").version
    })

    File.write!(Path.join(Files.dir(feeder.id), "now.png"), png(5, 5))
    on_exit(fn -> Files.remove(feeder.id) end)

    assert {:ok, %{"status" => "applied"}} =
             call(feeder, "request_widget_change", %{
               "widget" => "radar",
               "op" => "set_data",
               "values" => %{"radar" => "now.png"},
               "images" => %{"now.png" => "now.png"}
             })

    assert File.read!(Path.join(dir, "radar/images/now.png")) == png(5, 5)
  end

  test "a feeder's data goes only to the widget its check found", %{coordinator: c} do
    {:ok, _} =
      Schedules.write("radar-refresh", "---\nwhen: \"0 * * * *\"\n---\nDraw the radar.\n")

    {:ok, _} =
      call(c, "update_widget", %{
        "id" => "radar",
        "spec" => @spec_json,
        "fed_by" => "radar-refresh"
      })

    feeder =
      running_session(%{parent_id: c.id, name: "radar-refresh", origin: "schedule/radar-refresh"})

    Repo.insert!(%State{
      id: "radar-refresh",
      last_session_id: feeder.id,
      last_session_version: Schedules.get("radar-refresh").version
    })

    request = %{"widget" => "radar", "op" => "set_data", "values" => %{"radar" => "x.png"}}
    assert {:ok, batch} = Requests.prepare_all(feeder, [request])

    # Joseph gives the widget a new spec between the check and the write.
    {:ok, widget} = Widgets.get("radar")
    {:ok, _} = Widgets.update("radar", put_in(@spec_json, ["title"], "Radar now"))
    assert {:ok, _} = Widgets.get("radar")

    assert {:error, {:widget_requests, [{0, {:widget_changed, "radar"}}]}, []} =
             Requests.commit_all(feeder, batch)

    assert {:ok, %{values: values}} = Widgets.get("radar")
    assert values == widget.values
  end
end
