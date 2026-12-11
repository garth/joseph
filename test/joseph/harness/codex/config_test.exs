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

  test "a key part that is not a bare key is quoted" do
    assert Config.key([:projects, "/srv/a b.c", :trust_level]) ==
             ~s(projects."/srv/a b.c".trust_level)

    assert Config.key([:hooks, "SessionStart"]) == "hooks.SessionStart"
  end

  test "args/1 gives a -c for each setting" do
    assert Config.args([{"model_reasoning_effort", "high"}, {[:features, "shell_tool"], false}]) ==
             ["-c", ~s(model_reasoning_effort="high"), "-c", "features.shell_tool=false"]
  end
end
