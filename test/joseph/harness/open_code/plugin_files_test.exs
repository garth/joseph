defmodule Joseph.Harness.OpenCode.PluginFilesTest do
  # What the plugin leaves of a request and of the skills, run under node
  # with a stand-in for OpenCode's plugin context. personal_files_test.exs
  # does it with OpenCode itself.
  use ExUnit.Case, async: true

  alias Joseph.Harness.OpenCode
  alias Joseph.Workspaces.Git.Dirs

  @node System.find_executable("node")
  @left_out "(The Joseph server left out text here because it comes from the personal Claude Code " <>
              "files of the user, which OpenCode tasks do not send to a model. The file itself is " <>
              "unchanged. Reading or editing that text needs another harness.)"

  # Made-up rules: 60 words, none twice, twelve to a line.
  @mine 1..60
        |> Enum.map(&"mine#{<<rem(&1, 26) + ?a, div(&1, 26) + ?a>>}")
        |> Enum.chunk_every(12)
        |> Enum.map_join("\n", &Enum.join(&1, " "))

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
    File.write!(personal, @mine)
    File.write!(Path.join(real, "project/AGENTS.md"), "Ours.")
    {_, 0} = System.cmd("git", ["init", "-q", Path.join(real, "project")])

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
    {output, 0} = System.cmd(@node, [driver, plugin, script_file, Path.join(dir, "store.json")])
    Jason.decode!(output)
  end

  defp from(path, text), do: "Instructions from: #{path}\n#{text}"
  defp words(text, count), do: text |> String.split() |> Enum.take(count) |> Enum.join(" ")

  # What is left of a text in the instructions, and of the same text in a
  # message of the user's.
  defp left(dir, constants, text) do
    request = %{
      kind: "context",
      system: [%{type: "text", text: text}],
      messages: [%{role: "user", content: [%{type: "text", text: text}]}]
    }

    %{"requests" => [%{"system" => [%{"text" => system}], "messages" => [message]}]} =
      screened(dir, constants, %{requests: [request]})

    %{"content" => [%{"text" => said}]} = message
    {system, said}
  end

  test "personal text is cut from every part of every kind of request, and nothing else is",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    ours = from("#{real}/project/AGENTS.md", "Ours.\n\nMore of ours.")
    text = Enum.join([ours, from(personal, @mine), "Today."], "\n\n")
    kept = Enum.join([ours, from(personal, @left_out), "Today."], "\n\n")
    call = %{type: "tool-call", id: "1", name: "write", input: %{path: "a", content: text}}
    result = %{type: "tool-result", id: "1", result: %{type: "text", value: text}}

    parts = fn text ->
      [
        %{role: "system", content: [%{type: "text", text: text}]},
        %{role: "user", content: [%{type: "text", text: text}]},
        %{role: "assistant", content: [put_in(call.input.content, text)]},
        %{role: "tool", content: [put_in(result.result.value, text)]}
      ]
    end

    request = fn kind, text ->
      %{
        kind: kind,
        system: [%{type: "text", text: "You are an agent."}, %{type: "text", text: text}],
        messages: parts.(text),
        options: %{copy: text, maxTokens: 5},
        tools: %{read: %{description: text}}
      }
    end

    kinds = ~w(context compaction generate title)

    %{"requests" => requests} =
      screened(dir, constants, %{requests: for(kind <- kinds, do: request.(kind, text))})

    assert requests ==
             for(kind <- kinds, do: request.(kind, kept) |> Jason.encode!() |> Jason.decode!())
  end

  test "text is known without its spacing, line ends, case, marks and line numbers",
       %{dir: dir, constants: constants} do
    lines = String.split(@mine, "\n")

    for text <- [
          String.replace(@mine, "\n", "\r\n"),
          String.replace(@mine, " ", "\n  "),
          String.upcase(@mine),
          Enum.map_join(lines, "\n", &"+> * #{&1}"),
          Jason.encode!(@mine),
          lines |> Enum.with_index(1) |> Enum.map_join("\n", fn {line, n} -> "#{n}: #{line}" end),
          Enum.map_join(lines, "\n", &"notes/rules.md:12:#{&1}")
        ] do
      {system, said} = left(dir, constants, text)
      assert system =~ @left_out
      refute system =~ ~r/mine\w/i, text
      refute said =~ ~r/mine\w/i, text
    end
  end

  # A path as grep and rg give it: from the folder it is in, from the home
  # folder, and whole, with more words than a stretch may be broken by.
  @paths [
    "CLAUDE.md",
    "~/.claude/CLAUDE.md",
    "/srv/a/very/long/way/down/to/one-of/my/2026-12-29-task/home/.claude/CLAUDE.md"
  ]

  test "the path before each line of a search's result does not break up a file",
       %{dir: dir, constants: constants} do
    # Lines of 6 words too, which hold no run by themselves.
    short = @mine |> String.split() |> Enum.chunk_every(6) |> Enum.map(&Enum.join(&1, " "))

    for path <- @paths, lines <- [String.split(@mine, "\n"), short] do
      numbered = Enum.with_index(lines, 1)

      results = [
        Enum.map_join(numbered, "\n", fn {line, n} -> "#{path}:#{n}:#{line}" end),
        Enum.map_join(lines, "\n", &"#{path}:#{&1}"),
        Enum.map_join(numbered, "\n", fn {line, n} ->
          mark = if rem(n, 3) == 0, do: ":", else: "-"
          "#{path}#{mark}#{n}#{mark}#{line}"
        end),
        Enum.map_join(numbered, "\n", fn {line, n} ->
          "#{path}#{if rem(n, 3) == 0, do: ":", else: "-"}#{line}"
        end),
        "#{path}:\n" <> Enum.map_join(numbered, "\n", fn {line, n} -> "  Line #{n}: #{line}" end)
      ]

      for result <- results do
        {_, said} = left(dir, constants, result)
        assert said =~ @left_out, result
        refute said =~ ~r/mine\w/i, result
      end
    end
  end

  test "quotes in two files are not one stretch in a search's result",
       %{dir: dir, constants: constants} do
    [one, two, three, four, _] = String.split(@mine, "\n")
    [_, _, path] = @paths

    result =
      Enum.join(
        [
          "#{path}:1:#{one}",
          "#{path}:2:#{two}",
          "/other#{path}:1:#{three}",
          "/other#{path}:2:#{four}"
        ],
        "\n"
      )

    assert {_, ^result} = left(dir, constants, result)
  end

  test "a quoted rule stays in the conversation, and is cut from the instructions",
       %{dir: dir, constants: constants} do
    quoted = "Why does it say: #{words(@mine, 39)}?"
    assert left(dir, constants, quoted) == {"Why does it say: #{@left_out}?", quoted}
    long = "Why does it say: #{words(@mine, 40)}?"
    assert {cut, cut} = left(dir, constants, long)
    refute cut =~ "mine"
  end

  test "a short file is cut whole, and one of three words is not told from other text",
       %{dir: dir, personal: personal, constants: constants} do
    File.write!(personal, "Always answer in Welsh.")
    text = "Rules: always answer in Welsh. Ours."
    cut = "Rules: #{@left_out}. Ours."
    assert left(dir, constants, text) == {cut, cut}

    File.write!(personal, "Answer in Welsh.")
    assert left(dir, constants, "Answer in Welsh.") == {"Answer in Welsh.", "Answer in Welsh."}
  end

  test "what the project's own files say too stays, unless git does not have the file",
       %{dir: dir, real: real, constants: constants} do
    [first | rest] = String.split(@mine, "\n")
    project = Path.join(real, "project")
    File.write!(Path.join(project, "AGENTS.md"), "Ours. " <> first)
    text = Enum.join([first, "Between."] ++ rest, "\n")
    {system, _} = left(dir, constants, text)
    refute system =~ first

    {_, 0} = System.cmd("git", ["add", "AGENTS.md"], cd: project)
    {system, _} = left(dir, constants, text)
    assert system == "#{first}\nBetween.\n#{@left_out}"
  end

  test "a file that a personal one includes is personal too, and so is each in its folders",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    File.mkdir_p!(Path.join(real, "home/notes"))
    File.write!(Path.join(real, "home/notes/more.md"), @mine)
    File.write!(personal, "See @../notes/more.md for the rest of it.")
    assert left(dir, constants, @mine) == {@left_out, @left_out}

    File.write!(personal, "Nothing in here.")
    File.write!(Path.join(real, "home/.claude/skills/mine/extra.md"), @mine)
    assert left(dir, constants, @mine) == {@left_out, @left_out}
  end

  test "a file that a personal one includes is read again when it alone has changed",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    more = Path.join(real, "home/more.md")
    File.write!(more, "Nothing in here yet.")
    File.write!(personal, "See @../more.md for the rest of it.")
    request = %{kind: "context", system: [%{type: "text", text: @mine}], messages: []}
    requests = [request, Map.put(request, :write, %{more => @mine})]

    assert %{"requests" => [%{"system" => [before]}, %{"system" => [later]}]} =
             screened(dir, constants, %{requests: requests})

    assert {before["text"], later["text"]} == {@mine, @left_out}
  end

  test "a folder with a dot before its name holds no personal skill",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    File.write!(personal, "Nothing in here.")
    File.mkdir_p!(Path.join(real, "home/.claude/skills/.trash/old"))
    File.write!(Path.join(real, "home/.claude/skills/.trash/old/SKILL.md"), @mine)
    assert left(dir, constants, @mine) == {@mine, @mine}
  end

  test "text that was cut once is cut at a later launch, when the file has changed",
       %{dir: dir, personal: personal, constants: constants} do
    assert left(dir, constants, @mine) == {@left_out, @left_out}
    File.write!(personal, "Other rules, with nothing of the old ones.")
    assert left(dir, constants, @mine) == {@left_out, @left_out}
    assert File.read!(Path.join(dir, "store.json")) =~ "personal/ses_1"
    refute File.read!(Path.join(dir, "store.json")) =~ "mine"
  end

  test "an edit is refused where the agent was not shown what it takes away",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    minus = @mine |> String.split("\n") |> Enum.map_join("\n", &"-#{&1}")
    ours = Path.join(real, "project/AGENTS.md")

    edit = fn path, patch ->
      %{action: "edit", effect: "allow", resources: [path], metadata: %{files: [%{patch: patch}]}}
    end

    shell = &%{action: "shell", effect: "allow", resources: [&1]}

    refused = [
      edit.(personal, "-a\n+b"),
      edit.(ours, minus <> "\n+Short."),
      edit.(ours, "-Ours.\n+#{@left_out}"),
      shell.("echo '#{@left_out}' > #{personal}")
    ]

    allowed = [
      edit.(ours, "-Ours.\n+Ours, changed."),
      edit.(ours, " #{@left_out}\n-Ours.\n+Changed."),
      edit.(Path.join(real, "home/.claude/skills/new/SKILL.md"), "+A new skill."),
      shell.("cat #{personal}")
    ]

    request = %{kind: "context", system: [], messages: []}

    %{"questions" => questions} =
      screened(dir, constants, %{requests: [request], questions: refused ++ allowed})

    assert Enum.map(questions, & &1["effect"]) ==
             List.duplicate("deny", 4) ++ List.duplicate("allow", 4)

    assert hd(questions)["message"] =~ "another harness"
  end

  test "the note's words are refused only where the note could take the place of real text",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    ours = Path.join(real, "project/AGENTS.md")
    copy = Path.join(real, "elsewhere/copy.txt")
    File.write!(copy, @mine)
    note = "The Joseph server left out text here"
    wrapped = String.replace(@left_out, "personal Claude", "personal\nClaude")

    edit = fn path, patch ->
      %{action: "edit", effect: "allow", resources: [path], metadata: %{files: [%{patch: patch}]}}
    end

    shell = &%{action: "shell", effect: "allow", resources: [&1]}

    refused = [
      edit.(copy, "-#{words(@mine, 24)}\n+(#{note}.)"),
      edit.(Path.join(real, "project/new.md"), "+#{@left_out}"),
      shell.("echo '(#{note}.)' > #{personal}"),
      shell.("echo '(#{note}.)' > #{copy}"),
      shell.("cd #{Path.dirname(copy)} && echo '(#{note}.)' > copy.txt"),
      shell.("cat > new.md <<'END'\n#{wrapped}\nEND")
    ]

    allowed = [
      edit.(ours, "-const NOTE = \"#{note}\"\n+const SAID = \"#{note}\""),
      edit.(ours, "-  #{@left_out}\n+#{@left_out}"),
      edit.(ours, "+assert text =~ \"#{note}\""),
      shell.("grep -rn '#{note}' #{real}/project"),
      shell.("git commit -m 'Say why: #{note}' -- #{ours}")
    ]

    request = %{kind: "context", system: [], messages: []}

    %{"questions" => questions} =
      screened(dir, constants, %{requests: [request], questions: refused ++ allowed})

    assert Enum.map(questions, & &1["effect"]) ==
             List.duplicate("deny", 6) ++ List.duplicate("allow", 5)

    for question <- Enum.take(questions, 6),
        do: assert(question["message"] =~ "could put the note in place of that text")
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
