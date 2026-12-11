defmodule Joseph.Usage.JsonScanTest do
  use ExUnit.Case, async: true

  alias Joseph.Usage.JsonScan

  defp scan(text, paths \\ [["wanted"], ["account", "id"]], max \\ 1_048_576) do
    path = Path.join(System.tmp_dir!(), "joseph-scan-#{System.unique_integer([:positive])}")
    File.write!(path, text)
    on_exit(fn -> File.rm(path) end)
    JsonScan.values(path, paths, max)
  end

  test "takes the values asked for, at any depth asked, and nothing else" do
    text = ~s({"a": [1, {"wanted": 2}], "wanted": {"x": [true, null, -1.5e3]},
      "account": {"email": "someone@example.com", "id": "acct", "nested": {"id": 3}}})

    assert scan(text) ==
             {:ok,
              %{["wanted"] => ~s({"x": [true, null, -1.5e3]}), ["account", "id"] => ~s("acct")}}
  end

  test "a value asked for that is not there is left out" do
    assert scan(~s({"other": 1})) == {:ok, %{}}
    assert scan(~s({"account": "text"})) == {:ok, %{}}
    assert scan(~s({"account": [{"id": 1}]})) == {:ok, %{}}
  end

  test "reads values that run across the pieces the file is read in" do
    filler = String.duplicate("x", 70_000)
    text = ~s({"before": "#{filler}", "wanted": ["#{filler}", 1], "after": 2})

    assert {:ok, %{["wanted"] => value}} = scan(text)
    assert Jason.decode!(value) == [filler, 1]
  end

  test "leaves out a value longer than the limit" do
    assert scan(~s({"wanted": "#{String.duplicate("y", 50)}"}), [["wanted"]], 10) == {:ok, %{}}
  end

  # Review 2: with the colon after a requested key missing, the scan took
  # the next field's value instead.
  test "a file that is not one well-formed JSON object gives no values at all" do
    for text <- [
          ~s({"wanted" "x", "primaryApiKey": "secret"}),
          ~s({"wanted": 1, "primaryApiKey": "secret"),
          ~s({"wanted": 1} trailing),
          ~s({"wanted": 1}{}),
          ~s({"wanted": 01}),
          ~s({"wanted": 1.}),
          ~s({"wanted": -}),
          ~s({"wanted": tru}),
          ~s({"wanted": truex}),
          ~s({"wanted": "bad \\q escape"}),
          ~s({"wanted": "bad \\u12g4"}),
          "{\"wanted\": \"control \u0001 character\"}",
          ~s({"wanted": [1,]}),
          ~s({"wanted": 1,}),
          ~s({,"wanted": 1}),
          ~s({"wanted": 1 2}),
          ~s({"wanted": {"a" 1}}),
          ~s({"wanted"}),
          ~s(["wanted", 1]),
          ~s("wanted"),
          "",
          "   "
        ] do
      assert scan(text) == :error, "expected an error for #{inspect(text)}"
    end
  end

  test "a value asked for that appears twice gives no values" do
    assert scan(~s({"wanted": 1, "wanted": 2})) == :error
    assert scan(~s({"account": {"id": 1, "id": 2}})) == :error
  end

  test "a key written with escapes is not taken for one asked for" do
    assert scan(~s({"want\\u0065d": 1, "x": "\\"wanted\\": 2"})) == {:ok, %{}}
  end

  test "white space and escapes in strings are read as JSON has them" do
    text = "\n {\r\n\t\"wanted\" :\t\"a \\\" \\\\ \\/ \\b \\f \\n \\r \\t \\u00e9\" \n}\n"
    assert {:ok, %{["wanted"] => value}} = scan(text)
    assert Jason.decode!(value) == "a \" \\ / \b \f \n \r \t é"
  end

  test "a file that cannot be opened is an error of its own" do
    assert JsonScan.values("/nowhere/state.json", [["a"]]) == {:error, :enoent}
  end
end
