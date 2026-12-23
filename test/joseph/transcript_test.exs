defmodule Joseph.TranscriptTest do
  use ExUnit.Case, async: true

  alias Joseph.Transcript

  defp window(count, opts) do
    1..count//1
    |> Enum.reduce(Transcript.new(opts), fn n, window ->
      Transcript.add(window, %{kind: "said", text: "entry #{n}"})
    end)
    |> Transcript.finish()
  end

  defp numbers(result), do: Enum.map(result.entries, & &1.n)

  describe "the window" do
    test "keeps the most recent entries, numbered from 1" do
      result = window(50, limit: 5)

      assert numbers(result) == [46, 47, 48, 49, 50]
      assert Enum.map(result.entries, & &1.text) |> List.last() == "entry 50"
      assert result.total == 50
      assert result.earlier
    end

    test "defaults to 20 entries" do
      assert numbers(window(50, [])) == Enum.to_list(31..50)
    end

    test "says there is nothing earlier when the whole log fits" do
      result = window(3, limit: 5)

      assert numbers(result) == [1, 2, 3]
      refute result.earlier
    end

    test "pages back with before" do
      result = window(50, limit: 5, before: 46)

      assert numbers(result) == [41, 42, 43, 44, 45]
      assert result.earlier

      first = window(50, limit: 5, before: 4)
      assert numbers(first) == [1, 2, 3]
      refute first.earlier
    end

    test "gives what is new with after" do
      assert numbers(window(50, after: 47)) == [48, 49, 50]
      assert window(50, after: 50).entries == []
      refute window(50, after: 47).earlier
    end

    test "keeps the latest of what is new when it does not all fit" do
      result = window(50, after: 10, limit: 3)

      assert numbers(result) == [48, 49, 50]
      assert result.earlier
    end

    test "gives one entry alone between after and before" do
      assert numbers(window(50, after: 6, before: 8)) == [7]
    end

    test "never keeps more than 100 entries, and keeps none when asked for none" do
      assert length(window(300, limit: 5_000).entries) == 100

      none = window(10, limit: 0)
      assert none.entries == []
      assert none.total == 10
      assert none.earlier
    end

    test "falls back to the defaults for values that are not numbers in range" do
      assert numbers(window(30, limit: -1, after: "x", before: -3)) == Enum.to_list(11..30)
    end

    test "tells an adapter the number the next entry will get" do
      window = Transcript.new()
      assert Transcript.next(window) == 1
      assert window |> Transcript.add(%{kind: "said", text: "a"}) |> Transcript.next() == 2
    end
  end

  describe "present/2" do
    test "leaves a short entry as it is" do
      assert [%{n: 1, text: "short"} = entry] = Transcript.present([%{n: 1, text: "short"}])
      refute Map.has_key?(entry, :truncated)
    end

    test "keeps both ends of a long entry and says how much is left out" do
      text = String.duplicate("a", 3_000) <> String.duplicate("z", 3_000)

      assert [%{truncated: true, chars: 6_000, text: short}] =
               Transcript.present([%{n: 1, text: text}])

      assert String.starts_with?(short, "aaa")
      assert String.ends_with?(short, "zzz")
      assert short =~ "[… 5000 of 6000 characters left out …]"
      assert String.length(short) < 1_100
    end

    test "takes a larger limit, up to 8000 characters" do
      long = String.duplicate("a", 20_000)

      assert [%{text: text}] = Transcript.present([%{n: 1, text: long}], 5_000)
      assert String.length(text) in 5_000..5_100

      assert [%{text: text}] = Transcript.present([%{n: 1, text: long}], 1_000_000)
      assert String.length(text) in 8_000..8_100
    end

    test "counts characters, not bytes" do
      text = String.duplicate("é", 2_000)
      assert [%{chars: 2_000, text: short}] = Transcript.present([%{n: 1, text: text}])
      assert String.valid?(short)
    end

    # Review of PR #172, finding 8: only the text was masked, and a tool's
    # name, which an MCP server chooses, came through as written.
    test "masks every string in an entry, a tool's name included" do
      name = "lookup_ghp_" <> String.duplicate("a1B2c3D4e5", 3) <> "f6G7h8"
      token = String.replace_prefix(name, "lookup_", "")

      assert [%{tool: tool, kind: "tool_call", n: 1, text: "x"}] =
               Transcript.present([%{n: 1, kind: "tool_call", tool: name, text: "x"}])

      refute tool =~ token
    end

    # Review of PR #172, finding 9: arguments were made into lines before
    # they were masked, so a value known as a secret only by the record it
    # is in, such as a cookie's or a name/value pair's, came through.
    test "masks a call's arguments as data before it makes their lines" do
      arguments = %{
        "cookies" => [%{"name" => "sid", "value" => "plainword"}],
        "env" => [%{"name" => "DB_PASS", "value" => "correcthorse"}],
        "path" => "/tmp/a"
      }

      lines = Transcript.arguments(arguments)

      assert [%{text: text} = entry] =
               Transcript.present([%{n: 1, kind: "tool_call", text: lines, arguments: arguments}])

      refute Map.has_key?(entry, :arguments)
      refute text =~ "plainword"
      refute text =~ "correcthorse"
      assert text =~ "DB_PASS"
      assert text =~ "path: /tmp/a"

    end

    test "redacts before it shortens" do
      text = "GH_TOKEN=" <> String.duplicate("s", 5_000)
      assert [%{text: "GH_TOKEN=[redacted]"}] = Transcript.present([%{n: 1, text: text}])
    end
  end
end
