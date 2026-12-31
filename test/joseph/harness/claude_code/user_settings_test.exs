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

  defp use_folder(folder) do
    System.put_env("CLAUDE_CONFIG_DIR", folder)
    on_exit(fn -> System.delete_env("CLAUDE_CONFIG_DIR") end)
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
      "disableAllHooks" => false,
      "allowManagedHooksOnly" => true,
      "sandbox" => %{"enabled" => false, "autoAllowBashIfSandboxed" => true},
      "enabledMcpjsonServers" => ["invented-secret"],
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
    # The task's file is in ~/.claude, so rules from there mean the same as
    # they stand. From another folder they are written out.
    other = Path.join(home, "else_where-1.0/claude@home")
    File.mkdir_p!(other)

    rules = %{
      "Read(/notes/**)" => "Read(/#{other}/notes/**)",
      "Edit(/notes (old)/x)" => "Edit(/#{other}/notes (old)/x)",
      "Read(//etc/invented)" => "Read(//etc/invented)",
      "Read(~/invented/**)" => "Read(~/invented/**)",
      "Read(*.invented)" => "Read(*.invented)",
      "Read" => "Read",
      "Bash(/bin/invented *)" => "Bash(/bin/invented *)"
    }

    for key <- ~w(deny ask) do
      System.delete_env("CLAUDE_CONFIG_DIR")
      as_it_stands = %{"permissions" => %{key => Map.keys(rules)}}
      write(file, as_it_stands)
      assert UserSettings.read() == {:ok, as_it_stands}

      use_folder(other)
      write(Path.join(other, "settings.json"), as_it_stands)
      assert UserSettings.read() == {:ok, %{"permissions" => %{key => Map.values(rules)}}}
    end
  end

  test "a folder whose name would mean something in a pattern is refused", %{home: home} do
    # In a pattern `[ab]` is one character and `*` any number, so a rule
    # written out with such a name would miss the folder it is about.
    for name <- ["claude [ab]", "claude*", "what?", "{a,b}", "back\\slash", "!not", "a (b)"] do
      folder = Path.join(home, name)
      File.mkdir_p!(folder)
      use_folder(folder)
      file = Path.join(folder, "settings.json")

      write(file, %{"permissions" => %{"deny" => ["Read(/notes/**)"]}})
      log = capture_log(fn -> assert UserSettings.read() == {:error, :claude_settings} end)
      assert log =~ "settings.json could not be used"

      # Rules that are not about the folder do not need its name.
      rules = %{"permissions" => %{"deny" => ["Read(//etc/invented)", "WebFetch"]}}
      write(file, rules)
      assert UserSettings.read() == {:ok, rules}
    end
  end

  test "carries the switches that hold an agent back, and none that lets go", %{settings: file} do
    limits = %{
      "disableAutoMode" => "disable",
      "useAutoModeDuringPlan" => false,
      "enableAllProjectMcpServers" => false,
      "disableSkillShellExecution" => true,
      "permissions" => %{
        "disableAutoMode" => "disable",
        "disableBypassPermissionsMode" => "disable",
        "denyInsteadOfPrompting" => true,
        "blockReadsOutsideWorkingDirectories" => true,
        "blockWritesOutsideWorkingDirectories" => true
      }
    }

    write(file, limits)
    assert UserSettings.read() == {:ok, limits}

    # The value that asks for no limit is what a task has without it.
    write(file, %{
      "useAutoModeDuringPlan" => true,
      "enableAllProjectMcpServers" => true,
      "disableSkillShellExecution" => false,
      "permissions" => %{
        "denyInsteadOfPrompting" => false,
        "blockReadsOutsideWorkingDirectories" => false,
        "blockWritesOutsideWorkingDirectories" => false
      }
    })

    assert UserSettings.read() == {:ok, %{}}

    # With any other value the user may think there is a limit.
    for {name, value} <- [
          {"disableAutoMode", true},
          {"disableAutoMode", "invented-secret"},
          {"useAutoModeDuringPlan", "false"},
          {"enableAllProjectMcpServers", "false"},
          {"disableSkillShellExecution", 1},
          {"disableAllHooks", "true"},
          {"sandbox", true},
          {"permissions.disableAutoMode", false},
          {"permissions.disableBypassPermissionsMode", true},
          {"permissions.denyInsteadOfPrompting", "true"},
          {"permissions.blockReadsOutsideWorkingDirectories", 1},
          {"permissions.blockWritesOutsideWorkingDirectories", nil}
        ] do
      case String.split(name, ".") do
        [part, key] -> write(file, %{part => %{key => value}})
        [key] -> write(file, %{key => value})
      end

      log = capture_log(fn -> assert UserSettings.read() == {:error, :claude_settings} end)
      assert log =~ "settings.json could not be used"
      refute log =~ "invented-secret"
    end
  end

  # The command that starts the server's own MCP server in a task.
  defp own_command, do: [Application.fetch_env!(:joseph, :cli), "mcp"]

  test "carries the lists that keep MCP servers out", %{settings: file} do
    other = %{"serverCommand" => ["/invented/server", "--flag"]}
    joseph = %{"serverName" => "joseph"}

    for lists <- [
          %{"disabledMcpjsonServers" => ["invented"]},
          %{"deniedMcpServers" => []},
          %{
            "deniedMcpServers" => [
              %{"serverName" => "invented"},
              %{"serverUrl" => "https://*.example.com/*"},
              other
            ]
          },
          # Not the command the server's own is started with.
          %{"deniedMcpServers" => [%{"serverCommand" => ["mcp" | own_command()]}]},
          %{"allowedMcpServers" => [joseph]},
          %{"allowedMcpServers" => [joseph, %{"serverUrl" => "https://mcp.example.com/*"}]},
          %{"allowedMcpServers" => [%{"serverCommand" => own_command()}, other]}
        ] do
      write(file, lists)
      assert UserSettings.read() == {:ok, lists}
    end
  end

  test "a limit that cannot go inside is refused by its key", %{settings: file} do
    other = %{"serverCommand" => ["/invented/server"]}
    joseph = %{"serverName" => "joseph"}

    for {key, values} <- %{
          # The server's own hooks would be off too.
          "disableAllHooks" => [true],
          # Limits of a sandbox that is off count when a project turns it on.
          "sandbox" => [
            %{"enabled" => true},
            %{"enabled" => false, "filesystem" => %{"denyRead" => ["/invented"]}},
            %{"network" => %{"deniedDomains" => ["example.com"]}},
            %{"autoAllowBashIfSandboxed" => false}
          ],
          # Each keeps out the server a task reports through.
          "deniedMcpServers" => [[joseph], [%{"serverCommand" => own_command()}]],
          "allowedMcpServers" => [
            [],
            [%{"serverName" => "invented"}],
            [%{"serverUrl" => "https://mcp.example.com/*"}],
            # With a command on the list, a name lets in no server that is
            # started by one.
            [joseph, other]
          ]
        },
        value <- values do
      write(file, %{key => value})
      assert {key, UserSettings.read()} == {key, {:error, {:claude_setting, key}}}
    end
  end

  test "names the keys it leaves out that may hold an agent back, and no more of them",
       %{settings: file} do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    write(file, %{
      "model" => "invented-secret",
      "disableAutoMode" => "disable",
      "aLaterLimit" => "invented-secret",
      "hooks" => %{"Stop" => "invented-secret"},
      "sk-invented-secret" => 1,
      "permissions" => %{"deny" => [], "allow" => ["invented-secret"], "aLaterLimit" => true},
      "autoMode" => %{"allow" => ["$defaults"], "another" => "invented-secret"}
    })

    log = capture_log(fn -> assert {:ok, _} = UserSettings.read() end)

    assert log =~
             "may hold an agent back: aLaterLimit, autoMode.another, hooks, " <>
               "permissions.aLaterLimit, 1 more"

    refute log =~ "invented-secret"

    # With nothing to name there is nothing to say.
    write(file, %{"model" => "invented", "disableAutoMode" => "disable"})
    assert capture_log(fn -> assert {:ok, _} = UserSettings.read() end) == ""
  end

  test "says which switch turns off the mode a task starts in" do
    auto = %{"disableAutoMode" => "disable"}
    bypass = %{"disableBypassPermissionsMode" => "disable"}
    inside = %{"permissions" => auto}

    for rules <- [auto, inside] do
      assert UserSettings.modes(rules, "auto") ==
               {:error, {:claude_mode, "auto", "disableAutoMode"}}

      for mode <- ["bypassPermissions", "acceptEdits", nil],
          do: assert(UserSettings.modes(rules, mode) == :ok)
    end

    assert UserSettings.modes(%{"permissions" => bypass}, "bypassPermissions") ==
             {:error, {:claude_mode, "bypassPermissions", "disableBypassPermissionsMode"}}

    assert UserSettings.modes(%{"permissions" => bypass}, "auto") == :ok
    assert UserSettings.modes(%{}, "auto") == :ok
  end

  test "reads the file where the server's Claude Code has it", %{home: home, settings: file} do
    write(file, %{"permissions" => %{"deny" => ["WebFetch"]}})
    other = Path.join(home, "elsewhere")
    File.mkdir_p!(other)
    write(Path.join(other, "settings.json"), %{"permissions" => %{"deny" => ["Read(/x)"]}})

    use_folder(other)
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
      ~s({"includeCoAuthoredBy": "invented-secret"}),
      ~s({"disabledMcpjsonServers": "invented-secret"}),
      ~s({"disabledMcpjsonServers": [{"serverName": "invented-secret"}]}),
      ~s({"deniedMcpServers": "invented-secret"}),
      ~s({"deniedMcpServers": ["invented-secret"]}),
      ~s({"deniedMcpServers": [{"serverName": "invented-secret", "serverUrl": "x"}]}),
      ~s({"deniedMcpServers": [{"serverCommand": "invented-secret"}]}),
      ~s({"allowedMcpServers": [{"serverCommand": []}]}),
      ~s({"allowedMcpServers": [{"name": "invented-secret"}]})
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
