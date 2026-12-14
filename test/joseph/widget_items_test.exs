defmodule Joseph.WidgetItemsTest do
  use Joseph.DataCase

  alias Joseph.Widgets
  alias Joseph.Widgets.Spec

  @pace %{
    "title" => "Nutrients off pace today",
    "icon" => "hero-chart-bar",
    "data" => %{"values" => %{"off_pace" => "items", "note" => "string"}},
    "body" => %{
      "type" => "bars",
      "items" => %{"$value" => "off_pace"},
      "format" => "percent",
      "reference" => [%{"value" => 1, "label" => "On pace"}],
      "empty" => "Everything's on pace"
    }
  }

  @declared %{"off_pace" => "items"}

  @two [
    %{"label" => "Protein", "value" => 0.41, "tone" => "info", "note" => "31 of 76 g"},
    %{"label" => "Sodium", "value" => 1.62, "tone" => "warn"}
  ]

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-items-#{System.unique_integer([:positive])}")
    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      File.rm_rf!(root)
    end)

    %{dir: Path.join(root, "widgets")}
  end

  defp paths({:error, problems}), do: Enum.map(problems, & &1.path)

  describe "an items value" do
    test "a good list passes as it is, and so does an empty one" do
      assert {:ok, %{"off_pace" => @two}} = Spec.validate_values(%{"off_pace" => @two}, @declared)
      assert {:ok, %{"off_pace" => []}} = Spec.validate_values(%{"off_pace" => []}, @declared)
      assert {:ok, %{"off_pace" => nil}} = Spec.validate_values(%{"off_pace" => nil}, @declared)
    end

    test "each bad field is named by its path" do
      list = [
        %{"label" => "", "value" => 1},
        %{"label" => String.duplicate("a", 41), "value" => 1},
        %{"label" => "Fat\nand oil", "value" => 1},
        %{"label" => "Fibre", "value" => "lots"},
        %{"label" => "Iron", "value" => 1, "tone" => "red"},
        %{"label" => "Zinc", "value" => 1, "note" => String.duplicate("n", 81)},
        %{"label" => "Salt", "value" => 1, "colour" => "red"},
        %{"value" => 1},
        "Sugar",
        %{"label" => "Huge", "value" => 1.0e16},
        %{"label" => "   ", "value" => 1}
      ]

      assert paths(Spec.validate_values(%{"off_pace" => list}, @declared)) == [
               "/values/off_pace/0/label",
               "/values/off_pace/1/label",
               "/values/off_pace/2/label",
               "/values/off_pace/3/value",
               "/values/off_pace/4/tone",
               "/values/off_pace/5/note",
               "/values/off_pace/6/colour",
               "/values/off_pace/7/label",
               "/values/off_pace/8",
               "/values/off_pace/9/value",
               "/values/off_pace/10/label"
             ]
    end

    test "more than the most items, or not a list, is refused" do
      many = for i <- 1..21, do: %{"label" => "N#{i}", "value" => i}

      assert {:error, [%{path: "/values/off_pace", message: "at most 20 items are allowed"}]} =
               Spec.validate_values(%{"off_pace" => many}, @declared)

      for bad <- ["Protein 41%", 0.41, %{"label" => "Protein", "value" => 0.41}, true] do
        assert {:error, [%{path: "/values/off_pace", message: message}]} =
                 Spec.validate_values(%{"off_pace" => bad}, @declared)

        assert message =~ "expected a list of items"
      end
    end

    test "a list cannot go in a value of another type" do
      assert {:error, [%{message: message}]} =
               Spec.validate_values(%{"n" => @two}, %{"n" => "string"})

      assert message =~ "got a list"
    end

    test "the JSON Schema of values takes a list of items" do
      schema = Spec.values_schema()
      [_scalar, items] = schema["additionalProperties"]["anyOf"]
      assert items["maxItems"] == Spec.max_items()
      assert items["items"]["required"] == ["label", "value"]
      assert items["items"]["additionalProperties"] == false
      assert schema["description"] =~ "items value"
      assert Jason.encode!(schema)
    end
  end

  describe "a bars node" do
    test "a good spec passes, bound or with a literal list" do
      assert {:ok, _} = Spec.validate(@pace)

      literal = put_in(@pace, ["body", "items"], @two)
      assert {:ok, _} = Spec.validate(literal)

      vertical =
        @pace
        |> put_in(["body", "orientation"], "vertical")
        |> put_in(["body", "max"], 2)
        |> put_in(["body", "tone"], "info")
        |> put_in(["body", "empty"], %{"$value" => "note"})

      assert {:ok, _} = Spec.validate(vertical)
    end

    test "items must be bound to an items value or be a good list" do
      assert ["/body/items/$value"] =
               @pace
               |> put_in(["body", "items"], %{"$value" => "note"})
               |> Spec.validate()
               |> paths()

      assert ["/body/items"] =
               @pace |> put_in(["body", "items"], "Protein") |> Spec.validate() |> paths()

      assert ["/body/items/0/value"] =
               @pace
               |> put_in(["body", "items"], [%{"label" => "Protein", "value" => "x"}])
               |> Spec.validate()
               |> paths()

      assert ["/body/items"] =
               @pace
               |> Map.update!("body", &Map.delete(&1, "items"))
               |> Spec.validate()
               |> paths()
    end

    test "an items value cannot be shown by a node that takes something else" do
      spec = put_in(@pace, ["body"], %{"type" => "stat", "value" => %{"$value" => "off_pace"}})
      assert ["/body/value/$value"] = spec |> Spec.validate() |> paths()
    end

    test "bad fields are named" do
      spec =
        @pace
        |> put_in(["body", "orientation"], "diagonal")
        |> put_in(["body", "tone"], "red")
        |> put_in(["body", "empty"], "line\nbreak")
        |> put_in(["body", "reference"], [%{"value" => "one"}])

      assert Enum.sort(paths(Spec.validate(spec))) == [
               "/body/empty",
               "/body/orientation",
               "/body/reference/0/value",
               "/body/tone"
             ]
    end

    test "the JSON Schema has the node, with items as a list or a binding" do
      schema = Spec.json_schema()
      bars = schema["$defs"]["bars"]
      assert bars["required"] == ["type", "items"]
      assert bars["properties"]["orientation"] == %{"enum" => ["horizontal", "vertical"]}
      [list, binding] = bars["properties"]["items"]["anyOf"]
      assert list["type"] == "array"
      assert binding == %{"$ref" => "#/$defs/binding"}

      assert "items" in schema["properties"]["data"]["properties"]["values"][
               "additionalProperties"
             ]["enum"]
    end
  end

  describe "a widget with bars" do
    test "the list is written to data.json and read back", %{dir: dir} do
      {:ok, _} = Widgets.create("nutrients-pace", @pace)
      {:ok, widget} = Widgets.set_data("nutrients-pace", %{"off_pace" => @two})
      assert widget.values["off_pace"] == @two

      assert %{"values" => %{"off_pace" => [%{"label" => "Protein"} | _]}} =
               dir |> Path.join("nutrients-pace/data.json") |> File.read!() |> Jason.decode!()

      {:ok, read} = Widgets.get("nutrients-pace")
      assert read.values["off_pace"] == @two
      assert read.problems == []

      {:ok, emptied} = Widgets.set_data("nutrients-pace", %{"off_pace" => []})
      assert emptied.values["off_pace"] == []
    end

    test "a bad list in data.json is left out and named when the vault is read", %{dir: dir} do
      {:ok, _} = Widgets.create("nutrients-pace", @pace)

      File.write!(
        Path.join(dir, "nutrients-pace/data.json"),
        Jason.encode!(%{
          "values" => %{
            "off_pace" => [%{"label" => "Protein", "value" => 0.41, "html" => "<b>"}],
            "note" => "ok"
          }
        })
      )

      {:ok, widget} = Widgets.get("nutrients-pace")
      assert widget.values == %{"note" => "ok"}
      assert [%{path: "data.json/values/off_pace/0/html"}] = widget.problems
    end

    test "a write with a bad list is refused with its paths" do
      {:ok, _} = Widgets.create("nutrients-pace", @pace)

      assert {:error, {:invalid_data, [%{path: "/values/off_pace/0/value"}]}} =
               Widgets.set_data("nutrients-pace", %{
                 "off_pace" => [%{"label" => "Protein", "value" => nil}]
               })
    end

    test "a label or note that looks like a secret is refused" do
      {:ok, _} = Widgets.create("nutrients-pace", @pace)

      for item <- [
            %{"label" => "password: hunter2", "value" => 1},
            %{"label" => "Protein", "value" => 1, "note" => "token = abc123def456"},
            %{"label" => "ghp_8fK2mQ7xLp4ZrT9vWc3NbY6hJd1sGe5Ua0Ri", "value" => 1}
          ] do
        assert {:error, :secret} = Widgets.set_data("nutrients-pace", %{"off_pace" => [item]})
      end

      assert {:error, :secret} =
               Widgets.create(
                 "other",
                 put_in(@pace, ["body", "items"], [
                   %{"label" => "api_key: sk-abcdefabcdef", "value" => 1}
                 ])
               )
    end

    test "a list in data.json holding a secret is left out and named, never quoted",
         %{dir: dir} do
      {:ok, _} = Widgets.create("nutrients-pace", @pace)

      for item <- [
            %{"label" => "password: hunter2", "value" => 1},
            %{"label" => "Protein", "value" => 1, "note" => "token = abc123def456"}
          ] do
        File.write!(
          Path.join(dir, "nutrients-pace/data.json"),
          Jason.encode!(%{"values" => %{"off_pace" => [item], "note" => "ok"}})
        )

        {:ok, widget} = Widgets.get("nutrients-pace")
        assert widget.values == %{"note" => "ok"}
        assert [%{path: "data.json/values/off_pace", message: message}] = widget.problems
        refute message =~ "hunter2"
        refute message =~ "abc123"
      end
    end

    test "a value bound to the empty text is held to its line, in words for any node" do
      spec = put_in(@pace, ["body", "empty"], %{"$value" => "note"})
      {:ok, _} = Widgets.create("nutrients-pace", spec)

      assert {:error, {:invalid_data, [%{path: "/values/note", message: long}]}} =
               Widgets.set_data("nutrients-pace", %{"note" => String.duplicate("a", 121)})

      assert {:error, {:invalid_data, [%{path: "/values/note", message: broken}]}} =
               Widgets.set_data("nutrients-pace", %{"note" => "On pace\nall day"})

      assert long =~ "empty" and long =~ "120 characters"
      assert broken =~ "empty" and broken =~ "line breaks"
      refute long =~ "image"
      refute broken =~ "image"

      assert {:ok, _} = Widgets.set_data("nutrients-pace", %{"note" => "All on pace"})
    end

    test "inside a tab, values bound to a line are held to it as anywhere else" do
      image = %{
        "type" => "image",
        "source" => "radar.png",
        "alt" => %{"$value" => "alt"},
        "caption" => %{"$value" => "caption"}
      }

      spec = %{
        "title" => "Nutrients off pace",
        "data" => %{
          "values" => %{
            "off_pace" => "items",
            "note" => "string",
            "alt" => "string",
            "caption" => "string"
          }
        },
        "body" => %{
          "type" => "tabs",
          "tabs" => [
            %{
              "label" => "Today",
              "body" => put_in(@pace["body"], ["empty"], %{"$value" => "note"})
            },
            %{"label" => "Radar", "body" => image}
          ]
        }
      }

      {:ok, _} = Widgets.create("nutrients-pace", spec)

      for {name, value} <- [
            {"note", "On pace\nall day"},
            {"note", String.duplicate("a", 121)},
            {"alt", "​​"},
            {"alt", "one\ntwo"},
            {"caption", String.duplicate("a", 300)}
          ] do
        assert {:error, {:invalid_data, [%{path: path}]}} =
                 Widgets.set_data("nutrients-pace", %{name => value}),
               "#{name}: #{inspect(value)}"

        assert path == "/values/" <> name
      end

      assert {:ok, _} =
               Widgets.set_data("nutrients-pace", %{
                 "note" => "All on pace",
                 "alt" => "Rain radar",
                 "caption" => "Now"
               })
    end
  end
end
