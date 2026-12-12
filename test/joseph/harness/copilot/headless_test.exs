defmodule Joseph.Harness.Copilot.HeadlessTest do
  use ExUnit.Case, async: true

  alias Joseph.Harness.Copilot.{Catalogue, Headless}

  # A stand-in for `copilot --headless --stdio` that writes the answers in
  # $ANSWERS, framed, and then waits for its input to close.
  @stand_in """
  #!/bin/sh
  printf '%s\\n' "$@" > "$OUT/args"
  cat "$ANSWERS"
  exec cat > /dev/null
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-headless-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    command = Path.join(dir, "copilot")
    File.write!(command, @stand_in)
    File.chmod!(command, 0o755)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, command: command}
  end

  defp answers(dir, messages) do
    path = Path.join(dir, "answers")
    File.write!(path, Enum.map(messages, &Headless.frame/1))
    [{"ANSWERS", path}, {"OUT", dir}]
  end

  test "sends the requests and gives the answers in their order", %{dir: dir, command: command} do
    env =
      answers(dir, [
        # Copilot may send a notification of its own first.
        %{jsonrpc: "2.0", method: "session.event", params: %{}},
        %{jsonrpc: "2.0", id: 2, error: %{code: -32_000, message: "Not signed in"}},
        %{jsonrpc: "2.0", id: 1, result: %{"message" => "pong"}}
      ])

    assert {:ok, [{:ok, %{"message" => "pong"}}, {:error, "Not signed in"}]} =
             Headless.call([{"ping", %{}}, {"account.getQuota", %{}}],
               command: command,
               cd: dir,
               env: env
             )

    assert File.read!(Path.join(dir, "args")) == "--headless\n--stdio\n--no-auto-update\n"
  end

  test "gives up when an answer does not come in time", %{dir: dir, command: command} do
    env = answers(dir, [%{jsonrpc: "2.0", id: 1, result: %{}}])

    assert {:error, :timeout} =
             Headless.call([{"ping", %{}}, {"models.list", %{}}],
               command: command,
               cd: dir,
               env: env,
               timeout: 300
             )
  end

  test "says so when there is no copilot command", %{dir: dir} do
    assert {:error, :no_command} =
             Headless.call([{"ping", %{}}], command: Path.join(dir, "missing"), cd: dir)
  end

  test "reads messages split across chunks" do
    [one, two] =
      Enum.map(
        [%{id: 1, result: 1}, %{id: 2, result: 2}],
        &IO.iodata_to_binary(Headless.frame(&1))
      )

    {first, rest} = String.split_at(one <> two, 30)
    assert {[], ^first} = Headless.parse(first)
    assert {[%{"id" => 1}, %{"id" => 2}], ""} = Headless.parse(first <> rest)
  end

  describe "the catalogue" do
    test "takes each model's id and efforts, and leaves out a disabled one" do
      models = [
        %{"id" => "auto", "name" => "Auto"},
        %{
          "id" => "claude-sonnet-5.5",
          "name" => "Claude Sonnet 5.5",
          "policy" => %{"state" => "enabled"},
          "supportedReasoningEfforts" => ["low", "medium", "high", "xhigh", "max"]
        },
        %{"id" => "gpt-6.1-terra", "supportedReasoningEfforts" => ["low", "high"]},
        %{"id" => "grok-old", "policy" => %{"state" => "disabled"}},
        %{"name" => "No id"}
      ]

      assert Catalogue.parse(models) == [
               %{id: "auto", name: "Auto", efforts: []},
               %{
                 id: "claude-sonnet-5.5",
                 name: "Claude Sonnet 5.5",
                 efforts: ~w(low medium high xhigh max)
               },
               %{id: "gpt-6.1-terra", name: nil, efforts: ~w(low high)}
             ]
    end

    test "falls back to the list copilot help config prints" do
      text = """
        `logLevel`: log level for CLI; defaults to "default".

        `model`: AI model to use for Copilot CLI; can be changed with /model command.
          - "claude-sonnet-5.5"
          - "gpt-5.6-luna"

        `contextTier`: context window tier.
      """

      assert Catalogue.help_models(text) == [
               %{id: "claude-sonnet-5.5", name: nil, efforts: []},
               %{id: "gpt-5.6-luna", name: nil, efforts: []}
             ]
    end
  end
end
