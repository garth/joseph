defmodule Joseph.WidgetFilesTest do
  @moduledoc """
  A widget's files as the server finds them when something other than its
  own write left them: a hand edit holding a secret, a crash part way
  through a write, a second name, a reader that comes while a write is
  under way.
  """

  use Joseph.DataCase

  import Joseph.ImageFixtures
  import Joseph.SessionHelpers

  alias Joseph.Files
  alias Joseph.MCP.WidgetTools
  alias Joseph.Sessions
  alias Joseph.Widgets
  alias Joseph.Widgets.{UserActions, Widget}

  @secret "password: hunter2-Zq8xW3vB7nK1pL"

  @calories %{
    "title" => "Calories today",
    "icon" => "hero-fire",
    "data" => %{
      "values" => %{"eaten" => "number", "target" => "number"},
      "series" => %{"meals" => %{"unit" => "kcal"}}
    },
    "body" => %{
      "type" => "progress",
      "label" => "Eaten",
      "value" => %{"$value" => "eaten"},
      "max" => %{"$value" => "target"}
    }
  }

  setup do
    stop_sessions_on_exit()

    root =
      Path.join(System.tmp_dir!(), "joseph-widgetfiles-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :widgets)
      File.rm_rf!(root)
    end)

    dir = Path.join(root, "widgets")
    {:ok, _} = Widgets.create("cal", @calories, by: "joseph", notes: "Fed by hand.")

    {:ok, _} =
      Widgets.set_data("cal", %{"eaten" => 1840, "target" => 2300},
        series: %{"meals" => [%{"t" => "2026-12-12T08:00:00Z", "v" => 400}]}
      )

    %{dir: dir, folder: Path.join(dir, "cal")}
  end

  # Writes `text` in place of the file at `path`, as a hand edit would.
  defp put(path, text) do
    File.write!(path <> ".new", text)
    File.rename!(path <> ".new", path)
  end

  defp edit(path, from, to) do
    text = File.read!(path)
    assert text =~ from
    put(path, String.replace(text, from, to))
  end

  defp later(seconds \\ 5), do: DateTime.add(DateTime.utc_now(), seconds)

  describe "a widget.md withheld for a secret" do
    setup %{folder: folder} do
      path = Path.join(folder, "widget.md")
      edit(path, "Fed by hand.", "Fed by hand. #{@secret}")
      edit(path, "requested_by: joseph", ~s(requested_by: "#{@secret}"))
      %{path: path}
    end

    test "carries none of it on, to Joseph or to a repair", %{path: path} do
      assert {:ok, %Widget{spec: nil, spec_problem: :secret} = widget} = Widgets.get("cal")
      refute inspect(widget) =~ "hunter2"
      assert widget.notes == ""
      assert widget.requested_by == nil
      # What is not a secret is still read, so the repair keeps its identity.
      assert widget.version == 1
      assert widget.created != nil

      assert {:ok, result} = WidgetTools.run(nil, "get_widget", %{"id" => "cal"})
      refute inspect(result) =~ "hunter2"

      assert {:ok, %Widget{version: 2}} = Widgets.update("cal", @calories, now: later())
      refute File.read!(path) =~ "hunter2"
      assert {:ok, %Widget{spec: %{}, notes: "", values: %{"eaten" => 1840}}} = Widgets.get("cal")
    end

    test "carries none of it into the report of a delete" do
      joseph = running_session(%{kind: "coordinator", name: "coordinator"})
      {:ok, _where} = UserActions.delete("cal", nil)

      assert [input] = Sessions.list_inputs(joseph.id)
      refute input.body =~ "hunter2"
      assert %{"widget" => %{"id" => "cal", "notes" => nil}} = Jason.decode!(input.body)
    end
  end

  describe "problems found in a file" do
    test "never quote a secret, which is looked for before the spec is checked", %{
      folder: folder
    } do
      path = Path.join(folder, "widget.md")
      original = File.read!(path)

      # An unknown key and a node type that does not exist, both quoted by
      # the spec's checks, the key holding a secret.
      edit(path, ~s("type": "progress"), ~s("type": "nosuchnode", "#{@secret}": 1))

      assert {:ok, %Widget{spec: nil, spec_problem: :secret, problems: problems}} =
               Widgets.get("cal")

      assert [%{path: "widget.md", message: message}] = problems
      assert message =~ "password, token or key"
      refute inspect(problems) =~ "hunter2"

      # A front matter line that cannot be read.
      put(path, String.replace(original, "icon: hero-fire", "API_KEY=hunter2-Zq8xW3vB7nK1pL"))
      assert {:ok, %Widget{spec: nil, problems: problems}} = Widgets.get("cal")
      refute inspect(problems) =~ "hunter2"
      put(path, original)

      # A line of a series and a value's name in data.json.
      File.write!(Path.join(folder, "series/meals.csv"), "t,v\n#{@secret}\n")
      edit(Path.join(folder, "data.json"), ~s("eaten"), ~s("#{@secret}"))

      assert {:ok, %Widget{spec: %{}} = widget} = Widgets.get("cal")
      assert Enum.any?(widget.problems, &(&1.path == "series/meals.csv"))
      refute inspect(widget.problems) =~ "hunter2"
    end
  end

  describe "a data.json that cannot be read" do
    test "is never taken for an empty one", %{folder: folder} do
      path = Path.join(folder, "data.json")
      put(path, ~s({"values": {"eaten": 1840, "target": 2300}))

      assert {:ok, %Widget{values: values, data_problem: problem}} = Widgets.get("cal")
      assert values == %{}
      assert is_binary(problem)

      assert {:error, {:unreadable_data, "cal", _}} =
               Widgets.set_data("cal", %{"eaten" => 1}, now: later())

      assert File.read!(path) == ~s({"values": {"eaten": 1840, "target": 2300})
    end

    test "with a second name elsewhere is refused, and nothing written", %{
      dir: dir,
      folder: folder
    } do
      path = Path.join(folder, "data.json")
      before = File.read!(path)
      File.ln!(path, Path.join(dir, "elsewhere.json"))

      assert {:ok, %Widget{values: %{}, data_problem: problem}} = Widgets.get("cal")
      assert problem =~ "more than one name"

      assert {:error, {:unreadable_data, "cal", _}} =
               Widgets.set_data("cal", %{"eaten" => 1}, now: later())

      assert File.read!(path) == before
      assert File.stat!(path).links == 2
    end

    test "is not what a kept copy beside it makes: the values stay, and the copy goes", %{
      folder: folder
    } do
      path = Path.join(folder, "data.json")
      kept = Path.join(folder, ".data.json.abcdefgh.old")
      File.ln!(path, kept)

      # A reader that comes while a write holds the copy sees the file.
      assert {:ok, %Widget{values: %{"eaten" => 1840, "target" => 2300}, problems: []}} =
               Widgets.get("cal")

      assert {:ok, _} = Widgets.set_data("cal", %{"eaten" => 1900}, now: later())

      assert {:ok, %Widget{values: %{"eaten" => 1900, "target" => 2300}}} = Widgets.get("cal")
      refute File.exists?(kept)
      assert File.stat!(path).links == 1
    end
  end

  describe "what a crash part way through a write leaves" do
    test "is put right before the write reads the widget", %{folder: folder} do
      data = File.read!(Path.join(folder, "data.json"))

      # The crash came after data.json was moved aside and before its new
      # copy was put in place, with a temporary file of a series beside.
      File.rename!(Path.join(folder, "data.json"), Path.join(folder, ".data.json.Zz9_Zz9-.old"))
      File.write!(Path.join(folder, "series/.meals.csv.abcdefgh.tmp"), "half a file")

      assert {:ok, _} = Widgets.set_data("cal", %{"eaten" => 1900}, now: later())

      assert {:ok, %Widget{values: %{"eaten" => 1900, "target" => 2300}}} = Widgets.get("cal")
      refute File.exists?(Path.join(folder, ".data.json.Zz9_Zz9-.old"))
      refute File.exists?(Path.join(folder, "series/.meals.csv.abcdefgh.tmp"))
      assert data =~ "2300"
    end

    test "a widget.md with a second name is neither repaired nor written over", %{
      dir: dir,
      folder: folder
    } do
      path = Path.join(folder, "widget.md")
      before = File.read!(path)
      File.ln!(path, Path.join(dir, "elsewhere.md"))

      assert {:ok, %Widget{spec: nil, spec_problem: :unreadable}} = Widgets.get("cal")

      assert {:error, {:unreadable_spec, "cal", problem}} =
               Widgets.update("cal", @calories, now: later())

      assert problem =~ "more than one name"

      assert {:error, {:unreadable_spec, "cal", _}} =
               Widgets.set_data("cal", %{"eaten" => 1}, now: later())

      assert File.read!(path) == before
      assert File.stat!(path).links == 2
      assert WidgetTools.message({:unreadable_spec, "cal", problem}) =~ "not repaired"
    end
  end

  describe "who asked, or set the data" do
    # It can hold a task's name, which nothing checks when the task is
    # started; read back unchecked, a secret in it withheld the whole
    # widget.md, or named a problem on every read of data.json.
    test "is masked as it is written, so no read is spoilt by it", %{folder: folder} do
      by = "Joseph, for task #{@secret}"

      assert {:ok, _} = Widgets.set_data("cal", %{"eaten" => 1}, by: by)
      assert {:ok, widget} = Widgets.get("cal")
      assert widget.problems == []
      assert widget.updated_by =~ "Joseph, for task"
      refute widget.updated_by =~ "hunter2"
      refute File.read!(Path.join(folder, "data.json")) =~ "hunter2"

      assert {:ok, _} = Widgets.remove_data("cal", ["eaten"], [], by: by)
      assert {:ok, %{problems: [], updated_by: updated_by}} = Widgets.get("cal")
      refute updated_by =~ "hunter2"

      assert {:ok, _} = Widgets.create("cal-two", @calories, by: by)
      assert {:ok, made} = Widgets.get("cal-two")
      assert made.spec != nil and made.problems == []
      refute made.requested_by =~ "hunter2"

      assert {:ok, _} = Widgets.update("cal-two", Map.put(@calories, "title", "Two"), by: by)

      assert {:ok, %{spec: %{"title" => "Two"}, problems: [], requested_by: requested_by}} =
               Widgets.get("cal-two")

      refute requested_by =~ "hunter2"
    end

    test "is kept as it is when it holds no secret" do
      assert {:ok, _} = Widgets.set_data("cal", %{"eaten" => 2}, by: "Joseph, for task Calories")
      assert {:ok, %{updated_by: "Joseph, for task Calories"}} = Widgets.get("cal")
    end
  end

  describe "a picture a write is replacing" do
    setup %{dir: dir} do
      spec = %{
        "title" => "Radar",
        "data" => %{"values" => %{"radar" => "string"}},
        "body" => %{"type" => "image", "source" => %{"$value" => "radar"}, "alt" => "Radar"}
      }

      {:ok, _} = Widgets.create("radar", spec)

      {:ok, _} =
        Widgets.set_data("radar", %{"radar" => "r.png"},
          images: %{"r.png" => {:bytes, png(3, 3)}}
        )

      %{images: Path.join(dir, "radar/images")}
    end

    test "is still served beside the copy the write keeps, and not beside another", %{
      dir: dir,
      images: images
    } do
      File.ln!(Path.join(images, "r.png"), Path.join(images, ".r.png.abcdefgh.old"))
      assert {:ok, bytes, _meta} = Widgets.image("radar", "r.png")
      assert bytes == png(3, 3)
      assert {:ok, %Widget{images: %{"r.png" => _}, problems: []}} = Widgets.get("radar")

      File.rm!(Path.join(images, ".r.png.abcdefgh.old"))
      File.ln!(Path.join(images, "r.png"), Path.join(dir, "elsewhere.png"))
      assert Widgets.image("radar", "r.png") == :error
    end
  end

  describe "a change of spec refused for a limit" do
    test "loses no series file, a repair's or a stray's", %{folder: folder} do
      series = Path.join(folder, "series")
      stray = Path.join(series, "stray.csv")
      File.write!(stray, "t,v\n2026-12-01T00:00:00Z,1\n")
      meals = File.read!(Path.join(series, "meals.csv"))
      without_meals = put_in(@calories, ["data", "series"], %{})

      # A repair: the spec fails the checks, so the files the new spec
      # does not declare are dropped, with drop_data, but only once every
      # size has passed.
      edit(Path.join(folder, "widget.md"), ~s("type": "progress"), ~s("type": "nosuchnode"))
      Application.put_env(:joseph, :widgets, max_widget_bytes: 100)

      assert {:error, {:limit, _}} =
               Widgets.update("cal", without_meals, drop_data: true, now: later())

      assert File.read!(Path.join(series, "meals.csv")) == meals
      assert File.exists?(stray)

      Application.delete_env(:joseph, :widgets)
      assert {:ok, _} = Widgets.update("cal", @calories, drop_data: true, now: later())
      refute File.exists?(stray)

      # A widget whose spec passes: the stray, a file its spec does not
      # declare, and the series dropped stay when the write is refused.
      File.write!(stray, "t,v\n2026-12-01T00:00:00Z,1\n")
      Application.put_env(:joseph, :widgets, max_widget_bytes: 100)

      assert {:error, {:limit, _}} =
               Widgets.update("cal", without_meals, drop_data: true, now: later(10))

      assert File.read!(Path.join(series, "meals.csv")) == meals
      assert File.exists?(stray)

      # Once the write goes through, the stray goes with the series dropped.
      Application.delete_env(:joseph, :widgets)

      assert {:ok, _} =
               Widgets.update("cal", without_meals, drop_data: true, now: later(15))

      assert File.ls!(series) == []
    end
  end

  describe "pictures" do
    test "are read before the widgets' lock is taken", %{dir: dir} do
      task = running_session(%{name: "task"})
      on_exit(fn -> Files.remove(task.id) end)
      File.mkdir_p!(Files.dir(task.id))
      source = Path.join(Files.dir(task.id), "r.png")
      File.write!(source, png(4, 4))

      spec = %{
        "title" => "Radar",
        "data" => %{"values" => %{"radar" => "string"}},
        "body" => %{"type" => "image", "source" => %{"$value" => "radar"}, "alt" => "Radar"}
      }

      {:ok, _} = Widgets.create("radar", spec)
      test = self()

      holder =
        Task.async(fn ->
          Widgets.exclusive(fn ->
            send(test, :holding)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :holding

      writing =
        Task.async(fn ->
          Widgets.set_data("radar", %{"radar" => "r.png"},
            images: %{"r.png" => "/files/#{task.id}/r.png"}
          )
        end)

      # Once the write waits for the lock, the picture it names is gone:
      # it was read already.
      assert waiting_for_lock?(writing.pid)
      File.rm!(source)
      send(holder.pid, :release)
      Task.await(holder)

      assert {:ok, _} = Task.await(writing)
      assert File.read!(Path.join(dir, "radar/images/r.png")) == png(4, 4)
    end
  end

  defp waiting_for_lock?(pid, tries \\ 200) do
    {:current_stacktrace, stack} = Process.info(pid, :current_stacktrace)

    cond do
      Enum.any?(stack, &match?({m, _, _, _} when m in [:global, Joseph.Vault.Queue], &1)) -> true
      tries == 0 -> false
      true -> Process.sleep(10) && waiting_for_lock?(pid, tries - 1)
    end
  end
end
