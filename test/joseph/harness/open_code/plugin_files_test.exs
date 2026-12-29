defmodule Joseph.Harness.OpenCode.PluginFilesTest do
  # What the plugin leaves of a request and of the skills, run under node
  # with a stand-in for OpenCode's plugin context. personal_files_test.exs
  # does it with OpenCode itself.
  use ExUnit.Case, async: true

  alias Joseph.Harness.OpenCode
  alias Joseph.Workspaces.Git.Dirs

  @node System.find_executable("node")
  @left_out "(The Joseph server left out one of the user's personal files here.)"

  if @node == nil do
    @moduletag skip: "node is not installed"
  end

  setup do
    dir =
      Path.join(System.tmp_dir!(), "joseph-plugin-files-#{System.unique_integer([:positive])}")

    for name <- ~w(home/.claude/skills/mine project/skills/ours elsewhere/theirs),
        do: File.mkdir_p!(Path.join(dir, name))

    on_exit(fn -> File.rm_rf!(dir) end)
    real = Dirs.real(dir)
    personal = Path.join(real, "home/.claude/CLAUDE.md")
    File.write!(personal, "Mine.")
    File.write!(Path.join(real, "project/AGENTS.md"), "Ours.")

    constants = %{
      cli: System.find_executable("true"),
      session: "ses_1",
      role: "worker",
      relay: false,
      tools: [],
      project: Path.join(real, "project"),
      personal: [personal, Path.join(real, "home/.claude/skills")]
    }

    %{dir: dir, real: real, personal: personal, constants: constants}
  end

  defp screened(dir, constants, script) do
    plugin = Path.join(dir, "index.mjs")
    File.write!(plugin, OpenCode.plugin_source(constants))
    script_file = Path.join(dir, "script.json")
    File.write!(script_file, Jason.encode!(script))
    driver = Path.expand("test/support/fixtures/open_code/request_driver.mjs")
    {output, 0} = System.cmd(@node, [driver, plugin, script_file])
    Jason.decode!(output)
  end

  defp from(path, text), do: "Instructions from: #{path}\n#{text}"

  test "personal files are cut from the instructions of every kind of request, and nothing else is",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    ours = from("#{real}/project/AGENTS.md", "Ours.\n\nMore of ours.")
    # The file has changed since OpenCode read it.
    mine = from(personal, "Mine, as it was.\n\nMore of mine.")
    last = from("/run/instructions.md", "The server's.")
    files = Enum.join([ours, mine, last], "\n\n")
    # The last of the files, with another source's text after it.
    ends = Enum.join([ours, mine], "\n\n")

    requests =
      for kind <- ~w(context compaction generate title), text <- [files, ends] do
        sources = [%{key: "core/instructions", text: text}, %{key: "core/date", text: "Today."}]

        %{
          kind: kind,
          system: [
            %{type: "text", text: "You are an agent."},
            %{
              type: "text",
              text: text <> "\n\nToday.",
              metadata: %{experimental: %{instructions: sources}}
            }
          ],
          messages: [],
          options: %{copy: text <> "\n\nToday.", maxTokens: 5}
        }
      end

    %{"requests" => requests} = screened(dir, constants, %{requests: requests})

    for [first, second] <- Enum.chunk_every(requests, 2),
        {request, rest} <- [{first, [last, "Today."]}, {second, ["Today."]}] do
      kept = Enum.join([ours, @left_out | rest], "\n\n")
      assert [%{"text" => "You are an agent."}, %{"text" => ^kept}] = request["system"]
      assert request["options"] == %{"copy" => kept, "maxTokens" => 5}
    end
  end

  test "personal files are cut from the news of changed instructions, and what the agent read is left alone",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    ours = from("#{real}/project/AGENTS.md", "Ours.")
    mine = from(personal, "Mine.")
    diff = &"The instructions from #{&1} changed. Here's the diff:\n```diff\n-Old.\n+New.\n```"

    texts = %{
      "New instructions apply from:\n#{mine}\n\n#{ours}" =>
        "New instructions apply from:\n#{@left_out}\n\n#{ours}",
      "The instructions changed:\n#{mine}" => "The instructions changed:\n#{@left_out}",
      (diff.(personal) <> "\n\n" <> diff.("/srv/AGENTS.md") <> "\n\nToday.") =>
        @left_out <> "\n\n" <> diff.("/srv/AGENTS.md") <> "\n\nToday."
    }

    news =
      for {text, _} <- texts, do: %{role: "system", content: [%{type: "text", text: text}]}

    loaded = %{
      role: "user",
      content: [%{type: "text", text: mine}],
      metadata: %{instruction: %{paths: [personal]}}
    }

    read = %{role: "user", content: [%{type: "text", text: mine}]}
    request = %{kind: "context", system: [], messages: news ++ [loaded, read]}

    %{"requests" => [%{"messages" => messages}]} =
      screened(dir, constants, %{requests: [request]})

    assert for(%{"content" => [%{"text" => text}]} <- messages, do: text) ==
             Enum.map(texts, &elem(&1, 1)) ++ [@left_out, mine]
  end

  test "a link to a personal file counts as the file", %{
    dir: dir,
    real: real,
    personal: personal,
    constants: constants
  } do
    link = Path.join(real, "project/link.md")
    File.ln_s!(personal, link)
    system = [%{type: "text", text: from(link, "Mine.")}]
    request = %{kind: "context", system: system, messages: []}

    assert %{"requests" => [%{"system" => [%{"text" => @left_out}]}]} =
             screened(dir, constants, %{requests: [request]})
  end

  test "personal skills and a project's skills that lead out of it are not offered",
       %{dir: dir, real: real, constants: constants} do
    for name <- ~w(home/.claude/skills/mine project/skills/ours elsewhere/theirs),
        do: File.write!(Path.join([real, name, "SKILL.md"]), "A skill.")

    File.ln_s!("../../home/.claude/skills/mine", Path.join(real, "project/skills/linked"))
    File.ln_s!("../../elsewhere/theirs", Path.join(real, "project/skills/outside"))
    File.ln_s!("ours", Path.join(real, "project/skills/again"))

    skills =
      for name <- ~w(home/.claude/skills/mine elsewhere/theirs project/skills/ours
                     project/skills/linked project/skills/outside project/skills/again
                     project/skills/gone),
          do: %{id: name, path: Path.join([real, name, "SKILL.md"])}

    skills = skills ++ [%{id: "built-in", path: "skill://built-in/SKILL.md"}]

    assert %{
             "skills" => ~w(elsewhere/theirs project/skills/ours project/skills/again built-in),
             "transforms" => 1
           } = screened(dir, constants, %{skills: skills})
  end
end
