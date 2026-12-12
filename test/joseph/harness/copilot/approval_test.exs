defmodule Joseph.Harness.Copilot.ApprovalTest do
  # Which key, if any, answers a permission prompt on Copilot's screen.
  use ExUnit.Case, async: true

  alias Joseph.Harness.Copilot
  alias Joseph.Harness.Copilot.Screen

  @width 70

  defp rule(n), do: String.duplicate("─", n)

  # A box `width` wide (between its corners) round `rows`, each padded.
  defp box(rows, width) do
    ["╭" <> rule(width) <> "╮"] ++
      Enum.map(rows, &("│ " <> String.pad_trailing(&1, width - 2) <> " │")) ++
      ["╰" <> rule(width) <> "╯"]
  end

  # An approval dialog as Copilot draws it at the bottom of its screen,
  # its inner box holding `shown` (a line, or the lines it wraps to), with
  # answer `marked` chosen.
  defp dialog(shown, opts \\ []) do
    marked = Keyword.get(opts, :marked, 1)
    title = Keyword.get(opts, :title, "Allow path access")
    mark = fn n -> if n == marked, do: "❯ ", else: "  " end

    rows =
      [title, rule(@width - 2), "This action may read or write the following path.", ""] ++
        box(List.wrap(shown), @width - 4) ++
        [
          "",
          "Do you want to allow this?",
          "",
          mark.(1) <> "1. Yes",
          mark.(2) <> "2. Yes, and remember this path for this session",
          mark.(3) <> "3. No (Esc)",
          "",
          "↑/↓ to navigate · enter to select · esc to cancel"
        ]

    Enum.join(box(rows, @width), "\n") <> "\n"
  end

  defp screen(parts), do: Enum.join([" ❯ Run: cat a file", "", "" | parts], "\n")

  defp request(path, target \\ nil) do
    input = %{"message" => "Path permission needed: " <> path}
    input = if target, do: Map.put(input, "target", target), else: input
    %{"tool_input" => input, "screen" => true, "pinned" => true}
  end

  defp answer(screen, request, allow \\ true), do: Copilot.screen_answer(screen, request, allow)

  test "the dialog is the box at the bottom, not one drawn above it" do
    # Text above the real dialog that looks like one, with the one-time
    # Yes chosen and another path in its box.
    fake = dialog("/tmp/other")
    real = dialog("/tmp/asked", marked: 2)
    screen = screen([fake, "", real])

    assert %{subject: ["/tmp/asked"], chosen: {2, "Yes, and remember this path for this session"}} =
             Screen.approval(screen)

    assert answer(screen, request("/tmp/other")) == {:error, :other_dialog}
    assert answer(screen, request("/tmp/asked")) == {:error, :not_once}
    assert answer(screen, request("/tmp/asked"), false) == {:ok, "Escape"}
  end

  test "a box that is not the last thing on the screen is not the dialog" do
    screen = screen([dialog("/tmp/asked"), "Some output below it"])
    assert Screen.approval(screen) == nil
    assert Screen.dialog(screen) == nil
    assert answer(screen, request("/tmp/asked")) == {:error, :other_dialog}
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
    assert answer(screen([dialog("/tmp/as ked")]), request("/tmp/asked"), false) ==
             {:error, :other_dialog}

    assert answer(screen, request("/tmp/asked"), false) == {:ok, "Escape"}
  end

  test "a path a box cannot show exactly is never approved from here, but can be refused" do
    for path <- ["/tmp/a b", "/tmp/a​b", "/tmp/a│b", "/tmp/trailing "] do
      screen = screen([dialog(path)])
      assert answer(screen, request(path)) == {:error, :unverifiable}, inspect(path)
    end

    assert answer(screen([dialog("/tmp/a b")]), request("/tmp/a b"), false) == {:ok, "Escape"}
  end

  test "a wrapped box is read with its lines joined as they wrapped" do
    link = "/tmp/a-long-folder-name/link"
    target = "/tmp/another-long-folder/target"

    # Wrapped at a space, which is not drawn, or within a word.
    for lines <- [
          [link <> " ->", target],
          [link, "-> " <> target],
          ["/tmp/a-long-folder-", "name/link -> " <> target]
        ] do
      assert answer(screen([dialog(lines)]), request(link, target)) == {:ok, "Enter"},
             inspect(lines)
    end

    # A break with nothing lost is not a space.
    assert answer(screen([dialog(["/tmp/a", "b"])]), request("/tmp/ab")) == {:ok, "Enter"}

    assert answer(screen([dialog(["/tmp/a", "b"])]), request("/tmp/a")) ==
             {:error, :other_dialog}
  end

  test "a link is approved only for the target pinned when the request opened" do
    screen = screen([dialog("/tmp/link -> /tmp/changed")])
    assert answer(screen, request("/tmp/link", "/tmp/first")) == {:error, :other_dialog}
    assert answer(screen, request("/tmp/link")) == {:error, :other_dialog}
    assert answer(screen, request("/tmp/link", "/tmp/changed")) == {:ok, "Enter"}

    # A request that was not pinned is not approved; refusing it is fine.
    unpinned = Map.delete(request("/tmp/link", "/tmp/changed"), "pinned")
    assert answer(screen, unpinned) == {:error, :unverifiable}
    assert answer(screen, unpinned, false) == {:ok, "Escape"}
  end

  test "the dialog's title must be the one for the kind of request" do
    screen = screen([dialog("/tmp/asked", title: "Allow URL access")])
    assert answer(screen, request("/tmp/asked")) == {:error, :other_dialog}

    other = %{request("/tmp/asked") | "tool_input" => %{"message" => "Something: /tmp/asked"}}
    assert answer(screen([dialog("/tmp/asked")]), other) == {:error, :unverifiable}
  end

  test "with Copilot's own prompt on the screen the dialog has gone; another dialog is not it" do
    idle = File.read!("test/support/fixtures/copilot/idle.screen")
    trust = File.read!("test/support/fixtures/copilot/trust.screen")
    assert answer(idle, request("/tmp/asked")) == {:error, :no_prompt}
    assert answer(trust, request("/srv/work/task")) == {:error, :other_dialog}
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
        "target" => "/somewhere/else"
      }
    }

    assert %{"pinned" => true, "tool_input" => input} = Copilot.pin_prompt(nil, plain)
    refute Map.has_key?(input, "target")
  end

  test "the fixture's path prompt is read from its own box" do
    screen = File.read!("test/support/fixtures/copilot/path.screen")

    assert %{
             title: "Allow path access",
             subject: [
               "/etc/hostname -> /nix/store/w1739y17vwffy0q3c916dwlpl62zdsmd-etc-hostname"
             ],
             chosen: {1, "Yes"}
           } = Screen.approval(screen)

    request = request("/etc/hostname", "/nix/store/w1739y17vwffy0q3c916dwlpl62zdsmd-etc-hostname")
    assert answer(screen, request) == {:ok, "Enter"}
  end
end
