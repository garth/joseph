defmodule Joseph.Harness.Codex.ConfigTest do
  use ExUnit.Case, async: true

  alias Joseph.Harness.Codex.Config

  test "values are written as TOML" do
    assert Config.value("a \"b\"\nc\\d") == ~S("a \"b\"\nc\\d")
    assert Config.value(true) == "true"
    assert Config.value(30) == "30"
    assert Config.value(["a", "b"]) == ~s(["a", "b"])
    assert Config.value(%{type: "command", async: true}) == ~s({async = true, type = "command"})

    assert Config.value([%{hooks: [%{command: "x"}]}]) == ~s([{hooks = [{command = "x"}]}])
  end

  test "a key is made of bare keys, since Codex splits it at every dot and keeps quotes" do
    assert Config.key([:hooks, "SessionStart"]) == "hooks.SessionStart"
    assert Config.key([:features, :shell_tool]) == "features.shell_tool"

    assert_raise ArgumentError, fn -> Config.key([:projects, "/srv/repo", :trust_level]) end
    assert_raise ArgumentError, fn -> Config.args([{[:projects, "a.b"], "x"}]) end
  end

  test "a folder's path goes in the value, as a quoted key of an inline table" do
    assert Config.args([{[:projects], %{"/srv/a b.c" => %{trust_level: "trusted"}}}]) ==
             ["-c", ~s(projects={"/srv/a b.c" = {trust_level = "trusted"}})]
  end

  test "args/1 gives a -c for each setting" do
    assert Config.args([{"model_reasoning_effort", "high"}, {[:features, "shell_tool"], false}]) ==
             ["-c", ~s(model_reasoning_effort="high"), "-c", "features.shell_tool=false"]
  end
end
