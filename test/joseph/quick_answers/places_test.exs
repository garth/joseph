defmodule Joseph.QuickAnswers.PlacesTest do
  use ExUnit.Case, async: true

  alias Joseph.QuickAnswers.Places

  doctest Places

  defp name(said, word \\ "in", names \\ []) do
    with {:ok, place} <- Places.find(said, word, names), do: place.name
  end

  test "a name alone is the town of that name with the most people" do
    assert name("paris") == "Paris, France"
    assert name("london") == "London, United Kingdom"
    assert name("boston") == "Boston, Massachusetts, United States"
  end

  test "case and accents do not count, and nothing else is let off" do
    assert name("ZÜRICH") == name("zurich")
    assert name("sao paulo") == "São Paulo, Brazil"
    assert name("zuric") == :unlisted
    assert name("zurichh") == :unlisted
    assert name("new yor") == :unlisted
  end

  test "a region or a country after the name chooses the town" do
    assert name("paris texas") == "Paris, Texas, United States"
    assert name("boston lincolnshire") == "Boston, United Kingdom"
    assert name("washington dc") == "Washington D.C., United States"
    assert name("cambridge massachusetts") == "Cambridge, Massachusetts, United States"
    assert name("paris narnia") == :unlisted
  end

  test "an English town on a river or the coast is found by its short name" do
    assert name("newcastle england") == "Newcastle upon Tyne, United Kingdom"
    assert name("newcastle uk") == "Newcastle upon Tyne, United Kingdom"
    assert name("southend") == "Southend-on-Sea, United Kingdom"
    assert name("stoke") == "Stoke-on-Trent, United Kingdom"
  end

  test "a country, a county and a state are no town" do
    for said <- ["france", "ontario", "kent"], do: assert(name(said) == :unlisted, said)
  end

  test "a town whose name is a person's is found after \"in\" alone" do
    for said <- ["jackson", "charlotte", "sydney", "houston"] do
      assert is_binary(name(said)), said
      assert name(said, "near") == :private, said
      assert name(said, "for") == :private, said
    end

    assert is_binary(name("toronto", "for"))
    assert name("jackson mississippi", "near") == "Jackson, Mississippi, United States"
  end

  test "a title, a family word and a street are never looked up as a town" do
    for said <- ["mother", "doctor jackson", "aunt charlotte", "cousin tom", "acacia crescent"],
        word <- ["in", "near", "for"] do
      assert name(said, word) == :private, "#{word} #{said}"
    end

    assert name("jackson smith") == :unlisted
  end

  test "a name the server knows is private, a town or not" do
    assert name("toronto", "in", ["toronto"]) == :private
  end

  test "the coordinates are rounded to two places" do
    {:ok, place} = Places.find("toronto", "in")
    assert place == %{name: "Toronto, Canada", latitude: 43.65, longitude: -79.38}
  end

  test "the list is spelt as fold/1 spells a name, and every line is whole" do
    for {file, fields} <- [{"towns.txt", 9}, {"regions.txt", nil}] do
      lines =
        :joseph
        |> Application.app_dir("priv/towns/" <> file)
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.reject(&String.starts_with?(&1, "#"))

      assert length(lines) > 1000

      wrong =
        Enum.filter(lines, fn line ->
          [keys | rest] = String.split(line, "\t")

          (is_integer(fields) and length(rest) != fields - 1) or
            Enum.any?(String.split(keys, "|", trim: true), &(Places.fold(&1) != &1))
        end)

      assert Enum.take(wrong, 5) == []
    end
  end
end
