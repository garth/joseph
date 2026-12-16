defmodule Joseph.Harness.OpenCode.CatalogueTest do
  use ExUnit.Case, async: false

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

  describe "fetching the list" do
    setup do
      dir = Path.join(System.tmp_dir!(), "joseph-catalogue-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      command = Path.join(dir, "opencode")
      Application.put_env(:joseph, Joseph.Harness.OpenCode, command: command)
      Catalogue.forget()

      on_exit(fn ->
        Catalogue.forget()
        Application.delete_env(:joseph, Joseph.Harness.OpenCode)
        File.rm_rf!(dir)
      end)

      %{command: command}
    end

    defp answers(command, json) do
      File.write!(command, "#!/bin/sh\ncat <<'EOF'\n#{Jason.encode!(json)}\nEOF\n")
      File.chmod!(command, 0o755)
    end

    defp kept_for, do: elem(:persistent_term.get({Catalogue, :models}), 2)

    test "an answer with a list of models is kept for hours", %{command: command} do
      answers(command, @answer)
      assert [_, _, _] = Catalogue.models()
      assert kept_for() == :timer.hours(6)
    end

    test "an answer without a list of models is asked for again in minutes",
         %{command: command} do
      answers(command, %{"error" => "not signed in"})
      assert Catalogue.models() == []
      assert kept_for() == :timer.minutes(5)
    end

    test "OpenCode is run in a folder only the server's user can open", %{command: command} do
      out = Path.join(Path.dirname(command), "cwd")
      File.write!(command, "#!/bin/sh\npwd > #{out}\necho '{\"data\": []}'\n")
      File.chmod!(command, 0o755)

      assert Catalogue.models() == []
      {:ok, dir} = Joseph.Harness.OpenCode.command_dir()
      assert File.read!(out) |> String.trim() |> Path.expand() == Path.expand(dir)
      assert File.stat!(dir).mode |> Bitwise.band(0o777) == 0o700
    end

    @tag capture_log: true
    test "OpenCode is not run when its folder could be changed by others", %{command: command} do
      out = Path.join(Path.dirname(command), "ran")
      File.write!(command, "#!/bin/sh\ntouch #{out}\necho '{\"data\": []}'\n")
      File.chmod!(command, 0o755)

      open = Path.join(Path.dirname(command), "open")
      File.mkdir_p!(open)
      File.chmod!(open, 0o777)
      paths = Application.fetch_env!(:joseph, :paths)
      Application.put_env(:joseph, :paths, Keyword.put(paths, :runtime, Path.join(open, "rt")))
      on_exit(fn -> Application.put_env(:joseph, :paths, paths) end)

      assert {:error, reason} = Joseph.Harness.OpenCode.command_dir()
      assert reason =~ "others can write to"
      assert Catalogue.models() == []
      refute File.exists?(out)
    end
  end
end
