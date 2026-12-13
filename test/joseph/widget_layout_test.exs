defmodule Joseph.WidgetLayoutTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Sessions
  alias Joseph.Widgets
  alias Joseph.Widgets.{Layout, UserActions, Widget}

  setup do
    stop_sessions_on_exit()
    root = Path.join(System.tmp_dir!(), "joseph-layout-#{System.unique_integer([:positive])}")
    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      File.rm_rf!(root)
    end)

    Widgets.subscribe()
    %{dir: Path.join(root, "widgets")}
  end

  defp spec(title, size \\ "half"),
    do: %{"title" => title, "size" => size, "body" => %{"type" => "markdown", "text" => title}}

  # Widgets a, b, c and d, made a minute apart, oldest first.
  defp make(ids) do
    base = ~U[2026-12-13 09:00:00Z]

    ids
    |> Enum.with_index()
    |> Enum.each(fn {id, i} ->
      {:ok, _} = Widgets.create(id, spec(String.upcase(id)), now: DateTime.add(base, i * 60))
    end)
  end

  defp order, do: Enum.map(Widgets.list(), & &1.id)

  describe "Layout" do
    test "parse leaves out bad entries and repeats, and encode writes only what is set" do
      text = ~s({"widgets": [{"id": "a", "width": "full"}, {"id": "a"}, {"id": "Bad!"},
                 7, {"id": "b", "hidden": true, "width": "wide"}], "updated_by": "user"})

      assert {:ok, layout} = Layout.parse(text)

      assert layout.entries == [
               %{id: "a", width: "full", hidden: false},
               %{id: "b", width: nil, hidden: true}
             ]

      encoded = Layout.encode(layout)
      assert {:ok, ^layout} = Layout.parse(encoded)
      assert encoded =~ ~s("id": "a",\n      "width": "full")
      refute encoded =~ ~s("hidden": false)

      assert {:error, _} = Layout.parse("[1]")
      assert {:error, _} = Layout.parse("not json")
    end

    test "moves count only the shown widgets, and stop at the ends" do
      layout = %Layout{
        entries: [%{id: "a", width: nil, hidden: false}, %{id: "b", width: nil, hidden: true}]
      }

      live = ~w(a b c)

      {:ok, moved} = Layout.arrange(layout, live, {:move, "c", :up})
      assert Enum.map(moved.entries, & &1.id) == ~w(c a b)

      {:ok, same} = Layout.arrange(moved, live, {:move, "c", :up})
      assert same.entries == moved.entries

      {:ok, back} = Layout.arrange(moved, live, {:move, "c", :down})
      assert for(e <- back.entries, not e.hidden, do: e.id) == ~w(a c)

      assert {:error, {:hidden, "b"}} = Layout.arrange(layout, live, {:move, "b", :up})
      assert {:error, {:not_found, "z"}} = Layout.arrange(layout, live, {:move, "z", :up})
    end

    test "move_to, order and set" do
      live = ~w(a b c d)
      {:ok, l} = Layout.arrange(%Layout{}, live, {:move_to, "a", 2})
      assert Enum.map(l.entries, & &1.id) == ~w(b c a d)
      {:ok, l} = Layout.arrange(l, live, {:move_to, "d", 0})
      assert Enum.map(l.entries, & &1.id) == ~w(d b c a)
      {:ok, l} = Layout.arrange(l, live, {:move_to, "d", 99})
      assert Enum.map(l.entries, & &1.id) == ~w(b c a d)

      {:ok, l} = Layout.arrange(l, live, {:order, ~w(d a)})
      assert Enum.map(l.entries, & &1.id) == ~w(d a b c)

      assert {:error, {:invalid_layout, _}} = Layout.arrange(l, live, {:order, ~w(a a)})
      assert {:error, {:not_found, "z"}} = Layout.arrange(l, live, {:order, ~w(z)})

      {:ok, l} = Layout.arrange(l, live, {:set, "b", %{width: "full", hidden: true}})
      assert Layout.entry_for(l, "b") == %{id: "b", width: "full", hidden: true}
      {:ok, l} = Layout.arrange(l, live, {:set, "b", %{width: nil}})
      assert Layout.entry_for(l, "b") == %{id: "b", width: nil, hidden: true}

      assert {:error, {:invalid_layout, _}} =
               Layout.arrange(l, live, {:set, "b", %{width: "wide"}})

      assert {:error, {:invalid_layout, _}} =
               Layout.arrange(l, live, {:set, "b", %{hidden: "yes"}})
    end
  end

  describe "Widgets.list/0 and arrange/2" do
    test "with no layout the widgets are oldest first, and new ones go after the arranged", %{
      dir: dir
    } do
      make(~w(a b c))
      assert order() == ~w(a b c)
      refute File.exists?(Path.join(dir, "layout.json"))

      assert {:ok, widgets} = Widgets.arrange([{:move, "c", :up}, {:move, "c", :up}], by: "user")
      assert Enum.map(widgets, & &1.id) == ~w(c a b)
      assert order() == ~w(c a b)
      assert_received :widgets_arranged

      {:ok, _} = Widgets.create("d", spec("D"), now: ~U[2026-12-01 00:00:00Z])
      assert order() == ~w(c a b d)

      assert {:ok, layout} = Layout.parse(File.read!(Path.join(dir, "layout.json")))
      assert layout.updated_by == "user"
      assert Enum.map(layout.entries, & &1.id) == ~w(c a b)
    end

    test "width and hidden reach the widgets, the index and nothing else", %{dir: dir} do
      make(~w(a b))
      {:ok, before} = Widgets.get("a")

      {:ok, _} =
        Widgets.arrange([{:set, "a", %{width: "full"}}, {:set, "b", %{hidden: true}}],
          by: "user"
        )

      [a, b] = Widgets.list()
      assert {a.width, Widget.width(a), a.hidden} == {"full", "full", false}
      assert {b.width, Widget.width(b), b.hidden} == {nil, "half", true}

      # Arranging is not the spec: the version stays.
      {:ok, after_arrange} = Widgets.get("a")
      assert after_arrange.version == before.version

      assert File.read!(Path.join(dir, "WIDGETS.md")) =~ "- [B](b/widget.md) (hidden)"
    end

    test "a bad change writes nothing" do
      make(~w(a b))
      {:ok, _} = Widgets.arrange([{:move, "b", :up}], by: "user")

      assert {:error, {:not_found, "z"}} =
               Widgets.arrange([{:move, "a", :up}, {:set, "z", %{hidden: true}}], by: "user")

      assert order() == ~w(b a)
    end

    test "Joseph's changes set the mark for changes not seen; the user's do not" do
      make(~w(a b))
      Widgets.mark_seen(~U[2026-12-14 00:00:00Z])
      refute Widgets.unseen?(Widgets.marks())

      {:ok, _} = Widgets.arrange([{:move, "b", :up}], by: "user", now: ~U[2026-12-14 01:00:00Z])
      refute Widgets.unseen?(Widgets.marks())

      {:ok, _} = Widgets.arrange([{:move, "a", :up}], by: "Joseph", now: ~U[2026-12-14 02:00:00Z])
      assert Widgets.unseen?(Widgets.marks())
    end

    test "a deleted widget keeps its place and comes back shown where it was", %{dir: dir} do
      make(~w(a b c))

      {:ok, _} =
        Widgets.arrange([{:order, ~w(c b a)}, {:set, "b", %{hidden: true, width: "full"}}],
          by: "user"
        )

      {:ok, where} = Widgets.delete("b")
      assert order() == ~w(c a)
      assert [%{id: "b", title: "B", where: ^where, deleted_at: %DateTime{}}] = Widgets.deleted()

      # An unrelated change keeps the deleted widget's entry.
      {:ok, _} = Widgets.arrange([{:move, "a", :up}], by: "user")
      {:ok, layout} = Layout.parse(File.read!(Path.join(dir, "layout.json")))
      assert Enum.map(layout.entries, & &1.id) == ~w(a c b)

      {:ok, _} = Widgets.restore("b")
      assert order() == ~w(a c b)
      b = Enum.find(Widgets.list(), &(&1.id == "b"))
      assert {b.hidden, b.width} == {false, "full"}
      assert Widgets.deleted() == []
    end

    test "entries of widgets gone for good are dropped at the next write", %{dir: dir} do
      make(~w(a b))
      {:ok, _} = Widgets.arrange([{:order, ~w(b a)}], by: "user")
      {:ok, _} = Widgets.delete("b")
      File.rm_rf!(Path.join(dir, ".deleted"))

      {:ok, _} = Widgets.arrange([{:set, "a", %{width: "full"}}], by: "user")
      {:ok, layout} = Layout.parse(File.read!(Path.join(dir, "layout.json")))
      assert Enum.map(layout.entries, & &1.id) == ~w(a)
    end

    test "a layout.json that cannot be read is passed over", %{dir: dir} do
      make(~w(a b))
      File.write!(Path.join(dir, "layout.json"), "{oops")
      assert order() == ~w(a b)

      File.rm!(Path.join(dir, "layout.json"))
      File.ln_s!(Path.join(dir, "a/widget.md"), Path.join(dir, "layout.json"))
      assert order() == ~w(a b)
    end

    test "two arranges at once each keep the other's change, under the vault's lock" do
      make(~w(a b c d))

      tasks =
        for {id, i} <- Enum.with_index(~w(a b c d)) do
          Task.async(fn ->
            Process.sleep(rem(i, 2))
            Widgets.arrange([{:set, id, %{width: "full"}}], by: "user")
          end)
        end

      Enum.each(tasks, &({:ok, _} = Task.await(&1)))
      assert Enum.all?(Widgets.list(), &(&1.width == "full"))
    end

    test "arrange holds the widgets folder's lock while it reads and writes" do
      make(~w(a b))
      test = self()

      holder =
        Task.async(fn ->
          Joseph.Vault.locked(:widgets, fn ->
            send(test, :holding)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :holding
      arranging = Task.async(fn -> Widgets.arrange([{:move, "b", :up}], by: "user") end)
      refute Task.yield(arranging, 100)
      send(holder.pid, :release)
      Task.await(holder)
      assert {:ok, _} = Task.await(arranging)
      assert order() == ~w(b a)
    end
  end

  describe "the user's changes" do
    setup do
      joseph = running_session(%{kind: "coordinator", name: "coordinator"})
      %{joseph: joseph}
    end

    defp events(joseph, type) do
      for e <- Sessions.list_events(joseph.id), e.type == type, do: e
    end

    test "arranging is recorded in Joseph's log and sends no report", %{joseph: joseph} do
      make(~w(a b))
      {:ok, _} = UserActions.arrange([{:set, "a", %{hidden: true}}], "device-1")

      assert [%{sender: "user", device: "device-1", payload: payload}] =
               events(joseph, "widget_changed")

      assert %{"op" => "arrange", "by" => "user", "widget" => "a"} = payload
      assert [%{"op" => "set", "id" => "a", "hidden" => true}] = payload["changes"]
      assert Sessions.list_inputs(joseph.id) == []
    end

    test "a delete report names the feeder schedule in fed_by", %{joseph: joseph} do
      {:ok, _} = Widgets.create("fed", spec("Fed"), fed_by: "calories-refresh")
      {:ok, _} = UserActions.delete("fed", nil)

      assert [input] = Sessions.list_inputs(joseph.id)
      assert %{"widget" => %{"fed_by" => "calories-refresh"}} = Jason.decode!(input.body)
    end

    test "a delete sends Joseph one widget_deleted report, and a restore is recorded", %{
      joseph: joseph
    } do
      {:ok, _} =
        Widgets.create("calories", spec("Calories today"),
          notes: "Fed by the schedule calories-refresh."
        )

      {:ok, where} = UserActions.delete("calories", nil)

      assert [input] = Sessions.list_inputs(joseph.id)
      assert input.sender == "server"
      assert input.idempotency_key == "widget_deleted:" <> where
      report = Jason.decode!(input.body)
      assert report["type"] == "widget_deleted"
      assert report["by"] == "user"

      assert report["widget"] == %{
               "id" => "calories",
               "title" => "Calories today",
               "notes" => "Fed by the schedule calories-refresh.",
               "fed_by" => nil,
               "moved_to" => where
             }

      {:ok, _} = UserActions.restore("calories", nil)

      assert ["delete", "restore"] =
               Enum.map(events(joseph, "widget_changed"), & &1.payload["op"])

      # A restore tells Joseph nothing more.
      assert length(Sessions.list_inputs(joseph.id)) == 1
    end
  end
end
