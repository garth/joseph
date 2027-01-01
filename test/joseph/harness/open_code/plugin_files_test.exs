defmodule Joseph.Harness.OpenCode.PluginFilesTest do
  # What the plugin leaves of a request and of the skills, run under node
  # with a stand-in for OpenCode's plugin context. personal_files_test.exs
  # does it with OpenCode itself.
  use ExUnit.Case, async: true

  alias Joseph.Harness.OpenCode
  alias Joseph.Workspaces.Git.Dirs

  @left_out "(The Joseph server left out text here because it comes from the personal Claude Code " <>
              "files of the user, which OpenCode tasks do not send to a model. The file itself is " <>
              "unchanged. Reading or editing that text needs another harness.)"

  # Made-up rules: 60 words, none twice, twelve to a line.
  @mine 1..60
        |> Enum.map(&"mine#{<<rem(&1, 26) + ?a, div(&1, 26) + ?a>>}")
        |> Enum.chunk_every(12)
        |> Enum.map_join("\n", &Enum.join(&1, " "))

  if System.find_executable("node") == nil do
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

  defp screened(dir, constants, script, env \\ []) do
    plugin = Path.join(dir, "index.mjs")
    File.write!(plugin, OpenCode.plugin_source(constants))
    script_file = Path.join(dir, "script.json")
    File.write!(script_file, Jason.encode!(script))
    driver = Path.expand("test/support/fixtures/open_code/request_driver.mjs")
    args = [driver, plugin, script_file, Path.join(dir, "store.json")]
    {output, 0} = System.cmd(System.find_executable("node"), args, env: env)
    Jason.decode!(output)
  end

  defp from(path, text), do: "Instructions from: #{path}\n#{text}"
  defp words(text, count), do: text |> String.split() |> Enum.take(count) |> Enum.join(" ")

  # Words of a second personal file, none of them in the first.
  defp other(count),
    do: Enum.map_join(1..count, " ", &"theirs#{<<rem(&1, 26) + ?a, div(&1, 26) + ?a>>}")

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
        tools: %{
          read: %{
            description: text,
            input: %{
              type: "object",
              properties: %{path: %{type: "string", description: text}},
              required: ["path"]
            }
          }
        }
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

  test "a heading that the user's own rules for OpenCode have too does not hide the rest of a file",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    rule = words(@mine, 20)
    File.write!(personal, rule)
    rules = Path.join(real, "home/.config/opencode")
    File.mkdir_p!(rules)
    File.write!(Path.join(rules, "AGENTS.md"), words(@mine, 8) <> "\n\nAnswer briefly.")
    env = [{"XDG_CONFIG_HOME", Path.join(real, "home/.config")}, {"OPENCODE_CONFIG_DIR", nil}]

    said = fn text ->
      request = %{kind: "context", system: [], messages: [%{role: "user", content: text}]}

      %{"requests" => [%{"messages" => [%{"content" => said}]}]} =
        screened(dir, constants, %{requests: [request]}, env)

      said
    end

    assert said.("Is this right?\n#{rule}") == "Is this right?\n#{words(rule, 8)} #{@left_out}"

    # The part that is shared stays, and so does a quote of a longer file.
    assert said.(words(rule, 8)) == words(rule, 8)
    # With no record of the file as it was.
    File.rm!(Path.join(dir, "store.json"))
    File.write!(personal, @mine)
    assert said.(words(@mine, 39)) == words(@mine, 39)
  end

  test "a rule with a shared heading is cut whole at a later launch, when the file has changed",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    rule = words(@mine, 20)
    File.write!(personal, rule)
    File.write!(Path.join(real, "project/AGENTS.md"), words(@mine, 8))
    {_, 0} = System.cmd("git", ["add", "AGENTS.md"], cd: Path.join(real, "project"))
    cut = "#{words(rule, 8)} #{@left_out}"
    assert left(dir, constants, rule) == {cut, cut}
    File.write!(personal, "Other rules, with nothing of the old ones.")
    assert left(dir, constants, rule) == {cut, cut}
  end

  test "quotes of two personal files are not added up",
       %{dir: dir, real: real, constants: constants} do
    File.write!(Path.join(real, "home/.claude/skills/mine/SKILL.md"), other(60))
    text = "One says #{words(@mine, 32)} and one says #{other(8)}."
    assert {_, ^text} = left(dir, constants, text)

    question = %{
      action: "edit",
      effect: "allow",
      resources: [Path.join(real, "project/AGENTS.md")],
      metadata: %{files: [%{patch: "-#{text}\n+Short."}]}
    }

    script = %{requests: [%{kind: "context", messages: []}], questions: [question]}
    assert %{"questions" => [%{"effect" => "allow"}]} = screened(dir, constants, script)
  end

  test "a passage stays only while the project's file still has it",
       %{dir: dir, real: real, constants: constants} do
    ours = Path.join(real, "project/AGENTS.md")
    File.write!(ours, "Ours. " <> @mine)
    {_, 0} = System.cmd("git", ["add", "AGENTS.md"], cd: Path.dirname(ours))
    request = %{kind: "context", system: [%{type: "text", text: @mine}], messages: []}

    requests = [
      request,
      Map.put(request, :write, %{ours => "Ours."}),
      Map.put(request, :write, %{ours => @mine})
    ]

    %{"requests" => requests} = screened(dir, constants, %{requests: requests})

    assert for(%{"system" => [%{"text" => text}]} <- requests, do: text) ==
             [@mine, @left_out, @mine]
  end

  test "a figure beside a rule goes with it, and other figures stay",
       %{dir: dir, personal: personal, constants: constants} do
    rule = "Use this account number for all internal invoices: 12345678"
    phone = "020 7946 0958\nis the number to give to every caller who asks"
    File.write!(personal, "# Rules\n\n1. #{rule}\n2. #{phone}")

    for {text, kept} <- [
          {rule, @left_out},
          {"9: #{rule}\n10: 7 of ours.", "9: #{@left_out}\n10: 7 of ours."},
          {"9: Use this account number for all internal invoices:\n10: 12345678\n11: Ours.",
           "9: #{@left_out}\n11: Ours."},
          {"CLAUDE.md:3:1. #{rule}", "CLAUDE.md:3:#{@left_out}"},
          {"Call 020 7946 0958 is the number to give to every caller who asks.",
           "Call #{@left_out}."},
          {"Use this account number for all internal invoices: 5550199", "#{@left_out}: 5550199"}
        ] do
      assert {^kept, _} = left(dir, constants, text)
    end

    # A later launch knows the figure too, and the store does not have it.
    File.write!(personal, "Other rules, with nothing of the old ones.")
    assert {@left_out, _} = left(dir, constants, rule)
    refute File.read!(Path.join(dir, "store.json")) =~ "12345678"
  end

  test "a row of figures after a rule that ends in one of them stays whole",
       %{dir: dir, personal: personal, constants: constants} do
    rule = "Never let any line of our own code grow past 30"
    File.write!(personal, rule <> "\n\nAnswer briefly, and name the file.")

    for row <- ["12,24,30,48", "30,48", "12 | 30 | 48", "30: ours", "1.30"] do
      assert {cut, _} = left(dir, constants, "#{rule}\n#{row}\nOurs.")
      assert cut == "#{@left_out}\n#{row}\nOurs."
    end
  end

  test "names and values in a tool's schema stay as they are",
       %{dir: dir, personal: personal, constants: constants} do
    File.write!(personal, "Follow links when searching.")
    name = "follow_links_when_searching"
    said = "Follow links when searching."

    tool = fn text ->
      %{
        name: name,
        description: "Searches. #{text}",
        input: %{
          type: "object",
          properties: %{
            name => %{type: "boolean", description: text, default: said},
            description: %{type: "string", title: text, enum: [said, "no"]},
            enum: %{type: "string", description: text}
          },
          required: [name, "description"],
          anyOf: [%{const: said, description: text}]
        }
      }
    end

    request = fn text ->
      %{
        kind: "context",
        system: [],
        messages: [
          %{role: "assistant", content: [%{type: "tool-call", name: name, input: %{by: name}}]}
        ],
        tools: %{name => tool.(text)}
      }
    end

    assert %{"requests" => [sent]} = screened(dir, constants, %{requests: [request.(said)]})
    left_out = @left_out <> "."
    assert sent == request.(left_out) |> Jason.encode!() |> Jason.decode!()
  end

  test "a short rule that a longer file of the project has too stays",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    File.write!(personal, "Always answer in Welsh.")
    text = "This is what we ask of everyone: always answer in Welsh. Thank you."
    File.write!(Path.join(real, "project/AGENTS.md"), text)
    {_, 0} = System.cmd("git", ["add", "AGENTS.md"], cd: Path.join(real, "project"))
    assert left(dir, constants, text) == {text, text}
  end

  test "the project's Markdown files count by any of their endings",
       %{dir: dir, real: real, constants: constants} do
    for name <- ~w(a.markdown B.MD c.mdc) do
      project = Path.join(real, "project")
      File.write!(Path.join(project, name), @mine)
      assert left(dir, constants, @mine) == {@left_out, @left_out}
      {_, 0} = System.cmd("git", ["add", name], cd: project)
      assert left(dir, constants, @mine) == {@mine, @mine}
      {_, 0} = System.cmd("git", ["rm", "-qf", name], cd: project)
    end
  end

  describe "when git" do
    setup %{real: real} do
      ours = Path.join(real, "project/AGENTS.md")
      File.write!(ours, @mine)
      {_, 0} = System.cmd("git", ["add", "AGENTS.md"], cd: Path.dirname(ours))
      edit = %{action: "edit", effect: "allow", resources: [ours]}
      minus = @mine |> String.split("\n") |> Enum.map_join("\n", &"-#{&1}")

      request = %{
        kind: "context",
        fails: true,
        system: [%{type: "text", text: @mine}],
        messages: []
      }

      %{
        script: %{
          requests: [request],
          questions: [Map.put(edit, :metadata, %{files: [%{patch: minus}]})]
        }
      }
    end

    defp git(real, text) do
      File.mkdir_p!(Path.join(real, "bin"))
      File.write!(Path.join(real, "bin/git"), "#!/bin/sh\n" <> text)
      File.chmod!(Path.join(real, "bin/git"), 0o755)
      [{"PATH", Path.join(real, "bin") <> ":" <> System.get_env("PATH")}]
    end

    defp assert_stopped(%{"requests" => [request], "questions" => [question]}, why) do
      assert request["fails"] =~ "so nothing was sent to a model"
      assert request["fails"] =~ why
      assert request["system"] == [%{"type" => "text", "text" => @mine}]
      assert %{"effect" => "deny", "message" => message} = question
      assert message =~ "could not check"
    end

    test "fails, nothing is sent, whatever it said before that",
         %{dir: dir, real: real, constants: constants, script: script} do
      env = git(real, "printf 'other.md\\0'\necho 'fatal: index file corrupt' >&2\nexit 128\n")
      assert_stopped(screened(dir, constants, script, env), "fatal: index file corrupt")
    end

    test "fails, a quote that is short enough to stay is sent",
         %{dir: dir, real: real, constants: constants, script: script} do
      env = git(real, "echo 'fatal: index file corrupt' >&2\nexit 128\n")
      quoted = "Why does it say #{words(@mine, 8)}?"
      request = %{kind: "context", system: [], messages: [%{role: "user", content: quoted}]}
      [question] = script.questions
      question = put_in(question.metadata.files, [%{patch: "-#{quoted}\n+Short."}])

      assert %{"requests" => [sent], "questions" => [%{"effect" => "allow"}]} =
               screened(dir, constants, %{requests: [request], questions: [question]}, env)

      assert [%{"content" => ^quoted}] = sent["messages"]
    end

    test "lists more files than a call can take arguments, they are all read",
         %{dir: dir, real: real, constants: constants} do
      env = git(real, "yes AGENTS.md | head -n 135000 | tr '\\n' '\\0'\n")

      request = %{kind: "context", system: [%{type: "text", text: @mine}], messages: []}

      assert %{"requests" => [%{"system" => [%{"text" => @mine}]}]} =
               screened(dir, constants, %{requests: [request]}, env)
    end

    test "takes a damaged repository for none, nothing is sent",
         %{dir: dir, real: real, constants: constants, script: script} do
      File.write!(Path.join(real, "project/.git/HEAD"), "damaged")
      assert_stopped(screened(dir, constants, script), "not a git repository")

      # Nor when a repository further up is taken for the project's.
      {_, 0} = System.cmd("git", ["init", "-q", real])
      assert_stopped(screened(dir, constants, script), "not a git repository")

      # Nor when the project is a folder in it.
      inner = Path.join(real, "project/skills")
      constants = Map.put(constants, :project, inner)
      assert_stopped(screened(dir, constants, script), "not a git repository")
    end

    test "takes too long, nothing is sent",
         %{dir: dir, real: real, constants: constants, script: script} do
      env = git(real, "printf 'other.md\\0'\nexec sleep 60\n")
      constants = Map.put(constants, :git_timeout, 300)
      assert_stopped(screened(dir, constants, script, env), "ETIMEDOUT")
    end

    test "has lost a linked worktree's repository, nothing is sent",
         %{dir: dir, real: real, constants: constants, script: script} do
      File.rm_rf!(Path.join(real, "project/.git"))
      File.write!(Path.join(real, "project/.git"), "gitdir: #{real}/gone/.git/worktrees/one\n")
      assert_stopped(screened(dir, constants, script), "git could not list the project's files")
    end

    test "has no repository for the folder, the comparison goes on without one",
         %{dir: dir, real: real, constants: constants} do
      File.rm_rf!(Path.join(real, "project/.git"))
      text = "Ours. #{@mine}"
      assert left(dir, constants, text) == {"Ours. #{@left_out}", "Ours. #{@left_out}"}
    end

    test "may not look in a folder further up, a rule that is tracked there is left out",
         %{dir: dir, real: real, constants: constants, script: script} do
      File.rm_rf!(Path.join(real, "project/.git"))
      File.write!(Path.join(real, "project/AGENTS.md"), @mine)
      {_, 0} = System.cmd("git", ["init", "-q", real])
      {_, 0} = System.cmd("git", ["add", "project/AGENTS.md"], cd: real)
      File.ln_s!(real, Path.join(real, "elsewhere/link"))
      request = %{kind: "context", system: [%{type: "text", text: @mine}], messages: []}

      sent = fn ceilings ->
        env = [{"GIT_CEILING_DIRECTORIES", ceilings}]
        %{"requests" => [sent]} = screened(dir, constants, %{requests: [request]}, env)
        assert [%{"text" => text}] = sent["system"]
        text
      end

      # With no ceiling, the outer repository is the project's and shares it.
      assert sent.(nil) == @mine
      assert sent.(Path.join(real, "elsewhere")) == @mine

      assert sent.(real) == @left_out
      assert sent.("/nowhere:#{real}/") == @left_out
      assert sent.(Path.join(real, "elsewhere/link")) == @left_out

      # A ceiling does not hide a damaged repository below it.
      File.mkdir_p!(Path.join(real, "project/.git"))
      env = [{"GIT_CEILING_DIRECTORIES", real}]
      assert_stopped(screened(dir, constants, script, env), "not a git repository")
    end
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

  test "an edit in parts is refused when one of them takes away text that was cut",
       %{dir: dir, real: real, constants: constants} do
    ours = Path.join(real, "project/notes.txt")
    lines = String.split(@mine, "\n")
    File.write!(ours, Enum.join(["One."] ++ lines ++ ["Two.", "Three."], "\n"))

    edit = fn patch ->
      files = [%{file: ours, patch: "--- a\n+++ b\n" <> patch}]
      %{action: "edit", effect: "allow", resources: [ours], metadata: %{files: files}}
    end

    [first, _, third | _] = lines

    questions = [
      edit.("@@ -2 +2 @@\n-#{first}\n+a\n@@ -4 +4 @@\n-#{third}\n+b"),
      # What is beside it was shown.
      edit.("@@ -1,2 +1,2 @@\n-One.\n+1.\n #{first}\n@@ -8 +8 @@\n-Three.\n+3.")
    ]

    script = %{requests: [%{kind: "context", messages: []}], questions: questions}

    assert %{"questions" => [%{"effect" => "deny"}, %{"effect" => "allow"}]} =
             screened(dir, constants, script)
  end

  test "the note's words are refused only where the note could take the place of real text",
       %{dir: dir, real: real, personal: personal, constants: constants} do
    ours = Path.join(real, "project/AGENTS.md")
    copy = Path.join(real, "elsewhere/copy.txt")
    File.write!(copy, @mine)
    note = "The Joseph server left out text here"
    wrapped = String.replace(@left_out, "personal Claude", "personal\nClaude")

    early = String.replace(@left_out, "server left", "server\nleft")

    edit = fn path, patch ->
      %{action: "edit", effect: "allow", resources: [path], metadata: %{files: [%{patch: patch}]}}
    end

    shell = &%{action: "shell", effect: "allow", resources: [&1]}

    refused = [
      edit.(Path.join(real, "project/new.md"), "+" <> String.replace(early, "\n", "\n+")),
      edit.(copy, "-#{words(@mine, 24)}\n+(The Joseph server\n+left out text here.)"),
      shell.("cat > new.md <<'END'\n#{early}\nEND"),
      shell.("cat > #{personal} <<'END'\n(The Joseph server\n  left out text here.)\nEND"),
      shell.("printf '(The Joseph server\\nleft out text here.)' > #{personal}"),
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
             List.duplicate("deny", 11) ++ List.duplicate("allow", 5)

    for question <- Enum.take(questions, 11),
        do: assert(question["message"] =~ "could put the note in place of that text")
  end

  test "an edit that completes a note whose beginning is in the file is refused",
       %{dir: dir, real: real, constants: constants} do
    [start, rest] = String.split(@left_out, " because ")
    start = start <> " because"
    ours = Path.join(real, "project/notes.txt")
    File.write!(ours, "One.\n#{start}\nTwo.\nThree.\nFour.\nFive.\nSix.\nEnd.\n")

    edit = fn patch ->
      files = [%{file: ours, patch: patch}]
      %{action: "edit", effect: "allow", resources: [ours], metadata: %{files: files}}
    end

    refused = [
      edit.("@@ -1,3 +1,4 @@\n One.\n #{start}\n+#{rest}\n Two."),
      # With what comes between taken away.
      edit.("@@ -2,3 +2,2 @@\n #{start}\n-Two.\n-Three.\n+#{rest}"),
      # With no more of the file than the patch shows.
      edit.(" #{start}\n+#{rest}")
    ]

    allowed = [
      edit.("@@ -7,2 +7,3 @@\n Six.\n+#{rest}\n End."),
      edit.("@@ -1,2 +1,2 @@\n-One.\n+1.\n #{start}")
    ]

    script = %{requests: [%{kind: "context", messages: []}], questions: refused ++ allowed}
    %{"questions" => questions} = screened(dir, constants, script)
    assert Enum.map(questions, & &1["effect"]) == ~w(deny deny deny allow allow)

    # A note of a word to a line, most of which the patch does not show.
    lines = String.split(@left_out)
    [last, before] = lines |> Enum.reverse() |> Enum.take(2)
    File.write!(ours, Enum.join(["One." | Enum.drop(lines, -1)], "\n"))
    patch = "@@ -#{length(lines)} +#{length(lines)},2 @@\n #{before}\n+#{last}"
    script = %{script | questions: [edit.(patch)]}
    assert %{"questions" => [%{"effect" => "deny"}]} = screened(dir, constants, script)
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
