defmodule Joseph.Harness.Copilot.ApprovalTest do
  # Which key, if any, answers a permission prompt on Copilot's screen.
  use ExUnit.Case, async: true

  alias Joseph.Harness.Copilot
  alias Joseph.Harness.Copilot.Screen

  @width 120
  @hint "↑/↓ to navigate · enter to select · esc to cancel"

  defp rule(n), do: String.duplicate("─", n)

  # A box `width` wide (between its corners) round `rows`, each padded.
  defp box(rows, width) do
    ["╭" <> rule(width) <> "╮"] ++
      Enum.map(rows, &("│ " <> String.pad_trailing(&1, width - 2) <> " │")) ++
      ["╰" <> rule(width) <> "╯"]
  end

  # A path prompt as Copilot CLI 1.0.108 draws it at the bottom of its
  # screen (the fixture path.screen, and its source), its inner box
  # holding `shown` (a line, or the lines it wraps to), with answer
  # `marked` chosen.
  defp dialog(shown, opts \\ []) do
    marked = Keyword.get(opts, :marked, 1)
    title = Keyword.get(opts, :title, "Allow path access")
    access = Keyword.get(opts, :access, "read or write")
    noun = Keyword.get(opts, :noun, "path")
    directories = Keyword.get(opts, :directories)
    mark = fn n -> if n == marked, do: "❯ ", else: "  " end

    note =
      if Keyword.get(opts, :note, shown |> List.wrap() |> Enum.join() |> String.contains?("->")),
        do: [
          "Permission is checked against the resolved target shown after each arrow, not the symlink itself.",
          ""
        ],
        else: []

    {covers, third} =
      if directories,
        do:
          {["Read access covers this directory and its descendants:", ""] ++
             box(directories, @width - 4) ++ [""],
           ["Yes, allow Copilot to read files in the listed directory for this session"]},
        else: {[], []}

    these = if noun == "path", do: "this path", else: "these paths"
    labels = ["Yes", "Yes, and remember #{these} for this session"] ++ third ++ ["No (Esc)"]

    options = for {label, n} <- Enum.with_index(labels, 1), do: mark.(n) <> "#{n}. #{label}"

    sentence =
      "This action may #{access} the following #{noun} outside the paths currently allowed for this session."

    rows =
      [title, rule(@width - 2)] ++
        wrap(sentence, Keyword.get(opts, :wrap, @width - 4)) ++
        [""] ++
        box(List.wrap(shown), @width - 4) ++
        [""] ++ note ++ covers ++ ["Do you want to allow this?", ""] ++ options ++ ["", @hint]

    Enum.join(box(rows, @width), "\n") <> "\n"
  end

  # A paragraph as a dialog wraps it: at spaces, which are not drawn.
  defp wrap(text, width) do
    text
    |> String.split(" ")
    |> Enum.reduce([], fn
      word, [] ->
        [word]

      word, [line | rest] ->
        if String.length(line) + 1 + String.length(word) <= width,
          do: [line <> " " <> word | rest],
          else: [word, line | rest]
    end)
    |> Enum.reverse()
  end

  defp subject(%{"tool_input" => %{"message" => message}}),
    do: message |> String.split(": ", parts: 2) |> List.last()

  defp screen(parts), do: Enum.join([" ❯ Run: cat a file", "", "" | parts], "\n")

  defp request(path, target \\ nil) do
    input = %{"message" => "Path permission needed: " <> path}
    input = if target, do: Map.put(input, "target", target), else: input
    %{"tool_input" => input, "screen" => true, "pinned" => true}
  end

  # What Copilot's log shows it waiting on: one path prompt by default.
  defp asked(paths, opts \\ []) do
    prompt = %{
      "kind" => "path",
      "paths" => List.wrap(paths),
      "accessKind" => Keyword.get(opts, :access, "shell")
    }

    %{"id" => Keyword.get(opts, :id, "r1"), "prompt" => prompt}
  end

  # The facts an answer is checked against: the log's waiting requests
  # (those for `path` by default) and where paths lead (each to itself,
  # or as `links` says).
  defp facts(pending, links \\ %{}) do
    %{pending: pending, resolve: &Map.get(links, &1, &1)}
  end

  defp answer(screen, request, allow \\ true, facts \\ nil) do
    facts = facts || facts({:ok, [asked(subject(request))]})
    Copilot.screen_answer(screen, request, allow, facts)
  end

  test "the dialog is the box at the bottom, not one drawn above it" do
    # Text above the real dialog that looks like one, with the one-time
    # Yes chosen and another path in its box.
    fake = dialog("/tmp/other")
    real = dialog("/tmp/asked", marked: 2)
    screen = screen([fake, "", real])

    assert {:path,
            %{paths: ["/tmp/asked"], chosen: {2, "Yes, and remember this path for this session"}}} =
             Screen.permission(screen)

    assert answer(screen, request("/tmp/other")) == {:error, :other_dialog}
    assert answer(screen, request("/tmp/asked")) == {:error, :not_once}
    assert answer(screen, request("/tmp/asked"), false) == {:ok, "Escape"}
  end

  test "a box that is not the last thing on the screen is not the dialog" do
    screen = screen([dialog("/tmp/asked"), "Some output below it"])
    assert Screen.permission(screen) == nil
    assert Screen.dialog(screen) == nil
    assert answer(screen, request("/tmp/asked")) == {:error, :other_dialog}
    assert answer(screen, request("/tmp/asked"), false) == {:error, :other_dialog}
  end

  test "a dialog with any line out of shape answers nothing" do
    good = dialog("/tmp/asked")
    assert answer(screen([good]), request("/tmp/asked")) == {:ok, "Enter"}

    lines = String.split(good, "\n")
    at = fn text -> Enum.find_index(lines, &String.contains?(&1, text)) end
    put = fn index, line -> lines |> List.replace_at(index, line) |> Enum.join("\n") end

    broken = [
      # A line one wider than the rest, as a redraw half done leaves it.
      put.(at.("Do you want"), String.replace(Enum.at(lines, at.("Do you want")), " │", "  │")),
      # A line with no border on the right.
      put.(at.("2. Yes"), String.replace(Enum.at(lines, at.("2. Yes")), ~r/ │$/u, "  ")),
      # A line of the inner box one narrower, with its border inside.
      put.(at.("/tmp/asked"), String.replace(Enum.at(lines, at.("/tmp/asked")), " │ │", "│  │")),
      # The inner box without its bottom border.
      put.(at.("/tmp/asked") + 1, "│" <> String.duplicate(" ", @width) <> "│"),
      # A line of another, wider dialog drawn over this one.
      put.(at.("This action"), "│ " <> String.pad_trailing("Session in use", @width + 4) <> " │"),
      # A line of a dialog with its border moved in by one.
      put.(
        at.("Allow path"),
        " │" <> String.pad_trailing(" Allow path access", @width - 1) <> "│"
      )
    ]

    for screen <- broken do
      assert Screen.permission(screen([screen])) == nil, screen
      assert answer(screen([screen]), request("/tmp/asked")) == {:error, :other_dialog}
      assert answer(screen([screen]), request("/tmp/asked"), false) == {:error, :other_dialog}
    end
  end

  test "a dialog that is not in a known layout answers nothing" do
    for opts <- [
          [title: "Allow path access now"],
          [access: "delete"],
          [noun: "file"]
        ] do
      screen = screen([dialog("/tmp/asked", opts)])
      refute match?({:path, _}, Screen.permission(screen)), inspect(opts)
      assert answer(screen, request("/tmp/asked")) == {:error, :other_dialog}
    end

    # An answer missing, or one that is not where the layout has it.
    missing =
      String.replace(dialog("/tmp/asked"), "  2. Yes, and remember", "  3. Yes, and remember")

    assert Screen.permission(screen([missing])) == nil
  end

  test "a paragraph that wraps is read as one" do
    screen = screen([dialog("/tmp/asked", wrap: 40)])
    assert {:path, %{access: "read or write"}} = Screen.permission(screen)
    assert answer(screen, request("/tmp/asked")) == {:ok, "Enter"}
  end

  test "only an exact match is approved" do
    screen = screen([dialog("/tmp/asked")])
    assert answer(screen, request("/tmp/asked")) == {:ok, "Enter"}

    # Paths that differ only by a space or a box line are not the same.
    for shown <- ["/tmp/as ked", "/tmp/as│ked", "/tmp/asked/x", "/tmp/aske"] do
      assert answer(screen([dialog(shown)]), request("/tmp/asked")) == {:error, :other_dialog},
             shown
    end

    # Nor refused, when the request can be checked exactly.
    assert answer(screen([dialog("/tmp/zzz")]), request("/tmp/asked"), false) ==
             {:error, :other_dialog}

    assert answer(screen, request("/tmp/asked"), false) == {:ok, "Escape"}
  end

  test "a path a box cannot show exactly is never approved from here, but can be refused" do
    for path <- ["/tmp/a b", "/tmp/a​b", "/tmp/a│b", "/tmp/trailing ", "relative/path"] do
      screen = screen([dialog(path)])
      assert answer(screen, request(path)) == {:error, :unverifiable}, inspect(path)
    end

    assert answer(screen([dialog("/tmp/a b")]), request("/tmp/a b"), false) == {:ok, "Escape"}
  end

  test "a path that wraps onto a second line is never approved, but can be refused" do
    link = "/tmp/a-long-folder-name/link"
    target = "/tmp/another-long-folder/target"
    facts = facts({:ok, [asked(link)]}, %{link => target})

    # Wrapped at a space, which is not drawn, or within a word: a path with
    # a space where the line breaks would look the same.
    for lines <- [
          [link <> " ->", target],
          [link, "-> " <> target],
          ["/tmp/a-long-folder-", "name/link -> " <> target]
        ] do
      screen = screen([dialog(lines, note: true)])
      assert answer(screen, request(link, target), true, facts) == {:error, :other_dialog}
      assert answer(screen, request(link, target), false, facts) == {:ok, "Escape"}
    end

    # The same text on one line is approved.
    one = screen([dialog(link <> " -> " <> target)])
    assert answer(one, request(link, target), true, facts) == {:ok, "Enter"}

    # A break with nothing lost is still a break.
    assert answer(screen([dialog(["/tmp/a", "b"])]), request("/tmp/ab")) ==
             {:error, :other_dialog}
  end

  test "the log must show Copilot waiting on this request, and on no other" do
    screen = screen([dialog("/tmp/asked")])
    request = request("/tmp/asked")
    assert answer(screen, request, true, facts({:ok, [asked("/tmp/asked")]})) == {:ok, "Enter"}

    # Answered already, so the dialog on the screen is someone else's.
    assert answer(screen, request, true, facts({:ok, []})) == {:error, :other_dialog}
    assert answer(screen, request, false, facts({:ok, []})) == {:error, :other_dialog}

    # Two waiting: which one the dialog shows cannot be told.
    two = {:ok, [asked("/tmp/asked"), asked("/tmp/asked", id: "r2")]}
    assert answer(screen, request, true, facts(two)) == {:error, :unverifiable}
    assert answer(screen, request, false, facts(two)) == {:error, :unverifiable}

    # No log to read.
    assert answer(screen, request, true, facts({:error, :missing})) == {:error, :unverifiable}
    assert answer(screen, request, false, facts({:error, :missing})) == {:error, :unverifiable}

    # A path that looks the same on the screen but is not the same.
    for other <- ["/tmp/asked ", "/tmp/asked​", "/tmp/asked "] do
      waiting = facts({:ok, [asked(other)]})
      assert answer(screen, request, true, waiting) == {:error, :other_dialog}, inspect(other)
      assert answer(screen, request, false, waiting) == {:error, :other_dialog}, inspect(other)
    end

    # Pinned to one request when it opened: another, even for the same
    # path, is not it.
    pinned = Map.put(request, "copilot_request", %{"id" => "r1", "kind" => "path"})
    assert answer(screen, pinned, true, facts({:ok, [asked("/tmp/asked")]})) == {:ok, "Enter"}

    assert answer(screen, pinned, true, facts({:ok, [asked("/tmp/asked", id: "r9")]})) ==
             {:error, :other_dialog}

    # The dialog must say what the log's request may do.
    read = facts({:ok, [asked("/tmp/asked", access: "read")]})
    assert answer(screen, request, true, read) == {:error, :other_dialog}

    assert answer(screen([dialog("/tmp/asked", access: "read")]), request, true, read) ==
             {:ok, "Enter"}
  end

  test "a link is approved only while it leads to the target pinned when the request opened" do
    screen = screen([dialog("/tmp/link -> /tmp/changed")])
    links = %{"/tmp/link" => "/tmp/changed"}
    waiting = facts({:ok, [asked("/tmp/link")]}, links)

    assert answer(screen, request("/tmp/link", "/tmp/first"), true, waiting) ==
             {:error, :other_dialog}

    assert answer(screen, request("/tmp/link"), true, waiting) == {:error, :other_dialog}
    assert answer(screen, request("/tmp/link", "/tmp/changed"), true, waiting) == {:ok, "Enter"}

    # Changed again while the dialog shows the target it had when Copilot
    # asked: the approval would reach somewhere else.
    moved = facts({:ok, [asked("/tmp/link")]}, %{"/tmp/link" => "/tmp/elsewhere"})

    assert answer(screen, request("/tmp/link", "/tmp/changed"), true, moved) ==
             {:error, :target_changed}

    # A path that was no link and has become one.
    plain = screen([dialog("/tmp/file")])
    became = facts({:ok, [asked("/tmp/file")]}, %{"/tmp/file" => "/etc/shadow"})
    assert answer(plain, request("/tmp/file"), true, became) == {:error, :target_changed}
    assert answer(plain, request("/tmp/file"), false, became) == {:ok, "Escape"}

    # A request that was not pinned is not approved; refusing it is fine.
    unpinned = Map.delete(request("/tmp/link", "/tmp/changed"), "pinned")
    assert answer(screen, unpinned, true, waiting) == {:error, :unverifiable}
    assert answer(screen, unpinned, false, waiting) == {:ok, "Escape"}
  end

  test "the dialog's title must be the one for a path, and the request one for a path" do
    screen = screen([dialog("/tmp/asked", title: "Allow URL access")])
    assert answer(screen, request("/tmp/asked")) == {:error, :other_dialog}

    other = %{request("/tmp/asked") | "tool_input" => %{"message" => "Something: /tmp/asked"}}
    assert answer(screen([dialog("/tmp/asked")]), other) == {:error, :unverifiable}
  end

  test "a read prompt that offers its folders is answered from its first box" do
    shown = "/srv/data/report.csv"

    screen =
      screen([dialog(shown, access: "read", directories: ["/srv/data"])])

    read = facts({:ok, [asked(shown, access: "read")]})

    assert {:path, %{paths: [^shown], directories: ["/srv/data"], chosen: {1, "Yes"}}} =
             Screen.permission(screen)

    assert answer(screen, request(shown), true, read) == {:ok, "Enter"}
    assert answer(screen, request(shown), false, read) == {:ok, "Escape"}

    # The third answer reads the whole folder for the session: never typed.
    folders = screen([dialog(shown, access: "read", directories: ["/srv/data"], marked: 3)])
    assert answer(folders, request(shown), true, read) == {:error, :not_once}
  end

  test "the read prompt fixture, with its folders, is read whole" do
    screen = File.read!("test/support/fixtures/copilot/path_directories.screen")
    shown = "/srv/data/report.csv"
    read = facts({:ok, [asked(shown, access: "read")]})

    assert {:path, %{access: "read", paths: [^shown], directories: ["/srv/data"]}} =
             Screen.permission(screen)

    assert answer(screen, request(shown), true, read) == {:ok, "Enter"}
    assert answer(screen, request(shown), false, read) == {:ok, "Escape"}
  end

  test "a prompt that names several paths is never approved, but can be refused" do
    screen = screen([dialog(["/tmp/one", "/tmp/two"], noun: "paths")])
    waiting = facts({:ok, [asked(["/tmp/one", "/tmp/two"])]})
    pinned = Map.put(request("/tmp/one"), "copilot_request", %{"id" => "r1", "kind" => "path"})

    assert answer(screen, pinned, true, waiting) == {:error, :other_dialog}
    assert answer(screen, pinned, false, waiting) == {:ok, "Escape"}
  end

  test "a shell command's prompt can be refused but not approved from here" do
    screen = File.read!("test/support/fixtures/copilot/command.screen")

    assert {:command, %{title: "Read system hostname", command: ["cat /etc/hostname"]}} =
             Screen.permission(screen)

    request = %{
      "tool_input" => %{"message" => "Copilot wants to run a command", "command" => "x"},
      "screen" => true,
      "pinned" => true,
      "copilot_request" => %{"id" => "c1", "kind" => "commands"}
    }

    waiting =
      facts(
        {:ok,
         [
           %{
             "id" => "c1",
             "prompt" => %{
               "kind" => "commands",
               "fullCommandText" => "cat /etc/hostname",
               "intention" => "Read system hostname"
             }
           }
         ]}
      )

    assert answer(screen, request, false, waiting) == {:ok, "Escape"}
    assert answer(screen, request, true, waiting) == {:error, :unverifiable}

    # Not the command the log has waiting, or not pinned to it.
    other =
      put_in(elem(waiting.pending, 1), [Access.at(0), "prompt", "fullCommandText"], "rm -rf ~")

    assert answer(screen, request, false, %{waiting | pending: {:ok, other}}) ==
             {:error, :other_dialog}

    assert answer(screen, Map.delete(request, "copilot_request"), false, waiting) ==
             {:error, :unverifiable}
  end

  test "with Copilot's own prompt on the screen the dialog has gone; another dialog is not it" do
    idle = File.read!("test/support/fixtures/copilot/idle.screen")
    trust = File.read!("test/support/fixtures/copilot/trust.screen")
    assert answer(idle, request("/tmp/asked")) == {:error, :no_prompt}
    assert answer(trust, request("/srv/work/task")) == {:error, :other_dialog}
    assert answer(trust, request("/srv/work/task"), false) == {:error, :other_dialog}
    assert answer("Loading…\n", request("/tmp/asked")) == {:error, :other_dialog}
  end

  test "pinning a request records where a link leads, and drops a target it came with" do
    dir = Path.join(System.tmp_dir!(), "jc-pin-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "target"), "")
    File.ln_s!(Path.join(dir, "target"), Path.join(dir, "link"))
    {real, 0} = System.cmd("realpath", [dir])
    real = String.trim(real)

    link = %{"tool_input" => %{"message" => "Path permission needed: #{dir}/link"}}

    assert %{"pinned" => true, "tool_input" => %{"target" => target}} =
             Copilot.pin_prompt(nil, link)

    assert target == Path.join(real, "target")

    plain = %{
      "tool_input" => %{
        "message" => "Path permission needed: #{real}/target",
        "target" => "/somewhere/else",
        "command" => "rm -rf ~"
      },
      "copilot_request" => %{"id" => "forged"}
    }

    assert %{"pinned" => true, "tool_input" => input} = pinned = Copilot.pin_prompt(nil, plain)
    refute Map.has_key?(input, "target")
    refute Map.has_key?(input, "command")
    refute Map.has_key?(pinned, "copilot_request")
  end

  test "the fixture's path prompt is read from its own box" do
    screen = File.read!("test/support/fixtures/copilot/path.screen")
    target = "/nix/store/w1739y17vwffy0q3c916dwlpl62zdsmd-etc-hostname"

    assert {:path,
            %{
              access: "read or write",
              paths: [shown],
              note: true,
              chosen: {1, "Yes"}
            }} = Screen.permission(screen)

    assert shown == "/etc/hostname -> " <> target
    request = request("/etc/hostname", target)
    waiting = facts({:ok, [asked("/etc/hostname")]}, %{"/etc/hostname" => target})
    assert answer(screen, request, true, waiting) == {:ok, "Enter"}
  end
end
