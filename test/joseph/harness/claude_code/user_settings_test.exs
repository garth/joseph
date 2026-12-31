defmodule Joseph.Harness.ClaudeCode.UserSettingsTest do
  # What a sandboxed task is given of the user's Claude Code settings.
  # Every rule and secret here is invented.
  use ExUnit.Case

  import ExUnit.CaptureLog
  import Joseph.SandboxHelpers

  alias Joseph.Harness.ClaudeCode.UserSettings

  setup do
    home = Path.join(System.tmp_dir!(), "joseph-test/ucs-#{System.unique_integer([:positive])}")
    file = Path.join(home, ".claude/settings.json")
    File.mkdir_p!(Path.dirname(file))
    on_exit(fn -> File.rm_rf!(home) end)
    set_up(user_home: home)
    %{home: home, settings: file}
  end

  defp write(file, settings), do: File.write!(file, Jason.encode!(settings))

  test "carries the rules that hold an agent back and the attribution, and nothing else",
       context do
    rules = %{
      "permissions" => %{
        "deny" => ["Bash(invented-deny *)", "WebFetch"],
        "ask" => ["Bash(invented-ask *)"]
      },
      "autoMode" => %{
        "environment" => ["$defaults", "An invented place"],
        "allow" => ["$defaults", "An invented exception"],
        "soft_deny" => ["$defaults", "An invented rule"],
        "hard_deny" => ["$defaults", "Another invented rule"],
        "classifyAllShell" => true
      },
      "attribution" => %{"commit" => "", "pr" => "Invented", "sessionUrl" => false},
      "includeCoAuthoredBy" => false
    }

    others = %{
      "permissions" => %{
        "allow" => ["Bash(invented-secret *)"],
        "additionalDirectories" => ["/invented-secret"],
        "defaultMode" => "bypassPermissions",
        "aLaterKey" => "invented-secret"
      },
      "autoMode" => %{"aLaterKey" => ["invented-secret"]},
      "attribution" => %{"aLaterKey" => "invented-secret"},
      "env" => %{"KEY" => "invented-secret"},
      "hooks" => %{"Stop" => [%{"hooks" => [%{"command" => "invented-secret"}]}]},
      "disableAllHooks" => true,
      "apiKeyHelper" => "invented-secret",
      "awsAuthRefresh" => "invented-secret",
      "statusLine" => %{"type" => "command", "command" => "invented-secret"},
      "enabledPlugins" => %{"invented-secret" => true},
      "enableAllProjectMcpServers" => true,
      "model" => "invented-secret",
      "aLaterKey" => "invented-secret"
    }

    write(
      context.settings,
      Map.merge(rules, others, fn _key, a, b when is_map(a) -> Map.merge(a, b) end)
    )

    assert UserSettings.read() == {:ok, rules}

    # Only what is there is carried, and a part with nothing in it is not.
    write(context.settings, %{others | "attribution" => false})
    assert UserSettings.read() == {:ok, %{"attribution" => false}}
    write(context.settings, others)
    assert UserSettings.read() == {:ok, %{}}
  end

  test "a path that is about the settings' own folder stays about it", %{
    settings: file,
    home: home
  } do
    rules = %{
      "Read(/notes/**)" => "Read(/#{home}/.claude/notes/**)",
      "Edit(/notes (old)/x)" => "Edit(/#{home}/.claude/notes (old)/x)",
      "Read(//etc/invented)" => "Read(//etc/invented)",
      "Read(~/invented/**)" => "Read(~/invented/**)",
      "Read(*.invented)" => "Read(*.invented)",
      "Read" => "Read",
      "Bash(/bin/invented *)" => "Bash(/bin/invented *)"
    }

    for key <- ~w(deny ask) do
      write(file, %{"permissions" => %{key => Map.keys(rules)}})
      assert UserSettings.read() == {:ok, %{"permissions" => %{key => Map.values(rules)}}}
    end
  end

  test "reads the file where the server's Claude Code has it", %{home: home, settings: file} do
    write(file, %{"permissions" => %{"deny" => ["WebFetch"]}})
    other = Path.join(home, "elsewhere")
    File.mkdir_p!(other)
    write(Path.join(other, "settings.json"), %{"permissions" => %{"deny" => ["Read(/x)"]}})

    System.put_env("CLAUDE_CONFIG_DIR", other)
    on_exit(fn -> System.delete_env("CLAUDE_CONFIG_DIR") end)
    assert UserSettings.read() == {:ok, %{"permissions" => %{"deny" => ["Read(/#{other}/x)"]}}}
  end

  test "with no file, or an empty one, there is nothing to carry", %{settings: file} do
    assert UserSettings.read() == {:ok, %{}}
    File.write!(file, "\n")
    assert UserSettings.read() == {:ok, %{}}
    File.rm_rf!(Path.dirname(file))
    assert UserSettings.read() == {:ok, %{}}
  end

  test "a file that cannot be used is an error, and its text is not repeated", %{settings: file} do
    broken = [
      ~s({"permissions": {"deny": ["invented-secret"]),
      ~s(["invented-secret"]),
      ~s({"permissions": "invented-secret"}),
      ~s({"permissions": {"deny": "invented-secret"}}),
      ~s({"permissions": {"ask": [{"invented-secret": 1}]}}),
      ~s({"autoMode": ["invented-secret"]}),
      ~s({"autoMode": {"hard_deny": "invented-secret"}}),
      ~s({"autoMode": {"classifyAllShell": "invented-secret"}}),
      ~s({"attribution": "invented-secret"}),
      ~s({"attribution": {"commit": ["invented-secret"]}}),
      ~s({"includeCoAuthoredBy": "invented-secret"})
    ]

    for text <- broken do
      File.write!(file, text)
      log = capture_log(fn -> assert UserSettings.read() == {:error, :claude_settings} end)
      assert log =~ "settings.json could not be used"
      refute log =~ "invented-secret"
    end

    # A folder in its place, and a link that leads nowhere.
    File.rm!(file)
    File.mkdir!(file)
    assert capture_log(fn -> assert {:error, _} = UserSettings.read() end) =~ "cannot be read"
    File.rmdir!(file)
    File.ln_s!("/nowhere/invented", file)
    assert capture_log(fn -> assert {:error, _} = UserSettings.read() end) =~ "cannot be read"
  end
end
