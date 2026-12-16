defmodule Joseph.Harness.OpenCode.CatalogueTest do
  use ExUnit.Case, async: true

  alias Joseph.Harness.OpenCode.Catalogue

  @answer %{
    "location" => %{"directory" => "/tmp"},
    "data" => [
      %{
        "id" => "claude-haiku-5.5",
        "providerID" => "github-copilot",
        "name" => "Claude Haiku 5.5",
        "status" => "active",
        "enabled" => true,
        "settings" => %{"apiKey" => "secret"},
        "variants" => [%{"id" => "high", "settings" => %{}}, %{"id" => "low"}]
      },
      %{
        "id" => "big-pickle",
        "providerID" => "opencode",
        "status" => "beta",
        "enabled" => true,
        "variants" => []
      },
      %{"id" => "old", "providerID" => "x", "status" => "deprecated", "enabled" => true},
      %{"id" => "off", "providerID" => "x", "status" => "active", "enabled" => false},
      %{
        "id" => "custom",
        "providerID" => "x",
        "variants" => [%{"id" => "turbo"}, %{"id" => "none"}]
      },
      %{"id" => "", "providerID" => "x"},
      "junk"
    ]
  }

  test "models are named provider/model, with their variants as efforts" do
    assert Catalogue.parse(@answer) == [
             %{
               id: "github-copilot/claude-haiku-5.5",
               name: "Claude Haiku 5.5",
               efforts: ~w(high low)
             },
             %{id: "opencode/big-pickle", name: nil, efforts: []},
             %{id: "x/custom", name: nil, efforts: ~w(turbo none)}
           ]

    assert Catalogue.parse(%{"error" => "no"}) == []
  end

  test "the efforts are every variant, the usual levels in order first" do
    assert @answer |> Catalogue.parse() |> Catalogue.efforts() == ~w(none low high turbo)
  end
end
