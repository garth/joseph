defmodule Joseph.WidgetProgressTest do
  use ExUnit.Case, async: true

  alias Joseph.Widgets.Spec

  @values %{
    "eaten" => "number",
    "target" => "number",
    "standard" => "number",
    "note" => "string"
  }

  defp spec(fields, values \\ @values) do
    %{
      "title" => "Calories today",
      "data" => %{"values" => values, "series" => %{"weight" => %{"unit" => "kg"}}},
      "body" =>
        Map.merge(
          %{
            "type" => "progress",
            "value" => %{"$value" => "eaten"},
            "max" => %{"$value" => "standard"}
          },
          fields
        )
    }
  end

  defp paths({:error, problems}), do: Enum.map(problems, & &1.path)

  describe "marks" do
    test "take numbers, value bindings and series bindings, with labels" do
      assert {:ok, spec} =
               Spec.validate(
                 spec(%{
                   "marks" => [
                     %{"at" => 0, "label" => "0"},
                     %{"at" => %{"$value" => "target"}, "label" => "Target"},
                     %{"at" => %{"$value" => "standard"}, "label" => "Standard"},
                     %{"at" => %{"$series" => "weight"}}
                   ]
                 })
               )

      assert length(spec["body"]["marks"]) == 4
    end

    test "refuse a bad value, an unknown or mistyped binding, a long label and extra keys" do
      result =
        Spec.validate(
          spec(%{
            "marks" => [
              %{"at" => "1830"},
              %{"at" => %{"$value" => "nope"}},
              %{"at" => %{"$value" => "note"}},
              %{"at" => 1, "label" => String.duplicate("x", 25)},
              %{"at" => 1, "colour" => "red"},
              %{"label" => "no at"}
            ]
          })
        )

      assert paths(result) == [
               "/body/marks/0/at",
               "/body/marks/1/at/$value",
               "/body/marks/2/at/$value",
               "/body/marks/3/label",
               "/body/marks/4/colour",
               "/body/marks/5"
             ]
    end

    test "are at most six" do
      marks = for n <- 1..7, do: %{"at" => n}
      assert paths(Spec.validate(spec(%{"marks" => marks}))) == ["/body/marks"]
      assert paths(Spec.validate(spec(%{"marks" => %{"at" => 1}}))) == ["/body/marks"]
    end
  end

  describe "segments" do
    @segments [
      %{"to" => %{"$value" => "target"}, "tone" => "ok"},
      %{"to" => %{"$value" => "standard"}, "tone" => "warn"},
      %{"tone" => "bad"}
    ]

    test "take bound or literal boundaries, the last without to" do
      assert {:ok, _} = Spec.validate(spec(%{"segments" => @segments}))

      assert {:ok, _} =
               Spec.validate(
                 spec(%{
                   "segments" => [
                     %{"to" => 1830, "tone" => "ok"},
                     %{"to" => %{"$series" => "weight"}, "tone" => "warn"},
                     %{"to" => 2424, "tone" => "bad"}
                   ]
                 })
               )
    end

    test "need to on every segment but the last, and a tone from the list" do
      result =
        Spec.validate(
          spec(%{
            "segments" => [
              %{"tone" => "ok"},
              %{"to" => 2000, "tone" => "orange"},
              %{"to" => 2424},
              %{"tone" => "bad", "colour" => "#f00"}
            ]
          })
        )

      assert paths(result) == [
               "/body/segments/0/to",
               "/body/segments/1/tone",
               "/body/segments/2",
               "/body/segments/3/colour"
             ]
    end

    test "with literal boundaries that rise" do
      result =
        Spec.validate(
          spec(%{
            "segments" => [
              %{"to" => 2000, "tone" => "ok"},
              %{"to" => 1830, "tone" => "warn"},
              %{"tone" => "bad"}
            ]
          })
        )

      assert {:error, [%{path: "/body/segments/1/to", message: message}]} = result
      assert message =~ "greater than the one before"
    end

    test "refuse a binding to a value that is not a number, and an empty or long list" do
      assert paths(
               Spec.validate(
                 spec(%{
                   "segments" => [
                     %{"to" => %{"$value" => "note"}, "tone" => "ok"},
                     %{"tone" => "bad"}
                   ]
                 })
               )
             ) == ["/body/segments/0/to/$value"]

      assert paths(Spec.validate(spec(%{"segments" => []}))) == ["/body/segments"]

      many = for n <- 1..7, do: %{"to" => n, "tone" => "ok"}
      assert paths(Spec.validate(spec(%{"segments" => many}))) == ["/body/segments"]
    end

    test "cannot be given with thresholds or over" do
      result =
        Spec.validate(
          spec(%{
            "segments" => @segments,
            "thresholds" => [%{"at" => 0.8, "tone" => "warn"}],
            "over" => "bad"
          })
        )

      assert Enum.sort(paths(result)) == ["/body/over", "/body/thresholds"]
    end

    test "leave thresholds and over working as before" do
      assert {:ok, _} =
               Spec.validate(
                 spec(%{"thresholds" => [%{"at" => 0.8, "tone" => "warn"}], "over" => "bad"})
               )
    end
  end

  describe "the JSON Schema" do
    test "describes marks and segments and forbids segments beside thresholds or over" do
      progress = Spec.json_schema()["$defs"]["progress"]

      assert progress["properties"]["marks"]["description"] =~ "Ticks on the bar"
      assert progress["properties"]["marks"]["maxItems"] == 6
      assert progress["properties"]["marks"]["items"]["required"] == ["at"]
      assert progress["properties"]["segments"]["description"] =~ "past the last to"
      assert progress["properties"]["segments"]["items"]["required"] == ["tone"]

      assert progress["properties"]["segments"]["items"]["properties"]["tone"] == %{
               "enum" => Spec.tones()
             }

      assert %{"not" => %{"required" => ["segments", "thresholds"]}} in progress["allOf"]
      assert %{"not" => %{"required" => ["segments", "over"]}} in progress["allOf"]
      assert progress["description"] =~ "twice max"
      refute Map.has_key?(Spec.json_schema()["$defs"]["stat"], "allOf")
      assert Jason.encode!(Spec.json_schema())
    end
  end
end
