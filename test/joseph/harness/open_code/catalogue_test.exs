defmodule Joseph.Harness.OpenCode.CatalogueTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Joseph.Harness.OpenCode.Catalogue

  @answer %{
    "location" => %{"directory" => "/tmp"},
    "data" => [
      %{
        "id" => "claude-haiku-5.5",
        "providerID" => "github-copilot",
        "name" => "Claude Haiku 5.5",
        "status" => "active",
        "enabled" => true,
        "settings" => %{"apiKey" => "secret"},
        "variants" => [%{"id" => "high", "settings" => %{}}, %{"id" => "low"}]
      },
      %{
        "id" => "big-pickle",
        "providerID" => "opencode",
        "status" => "beta",
        "enabled" => true,
        "variants" => []
      },
      %{"id" => "old", "providerID" => "x", "status" => "deprecated", "enabled" => true},
      %{"id" => "off", "providerID" => "x", "status" => "active", "enabled" => false},
      %{
        "id" => "custom",
        "providerID" => "x",
        "variants" => [%{"id" => "turbo"}, %{"id" => "none"}]
      },
      %{"id" => "", "providerID" => "x"},
      "junk"
    ]
  }

  test "models are named provider/model, with their variants as efforts" do
    assert Catalogue.parse(@answer) == [
             %{
               id: "github-copilot/claude-haiku-5.5",
               name: "Claude Haiku 5.5",
               efforts: ~w(high low)
             },
             %{id: "opencode/big-pickle", name: nil, efforts: []},
             %{id: "x/custom", name: nil, efforts: ~w(turbo none)}
           ]

    assert Catalogue.parse(%{"error" => "no"}) == []
  end

  test "the efforts are every variant, the usual levels in order first" do
    assert @answer |> Catalogue.parse() |> Catalogue.efforts() == ~w(none low high turbo)
  end

  # Stands in for OpenCode's private server: the test answers over HTTP, and
  # the command is a script that says where, keeps what it was given and, as
  # `opencode serve --stdio` does, runs until its input closes.
  defmodule Stand do
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(agent), do: agent

    @impl true
    def call(conn, agent) do
      {status, body} =
        Agent.get_and_update(agent, fn state ->
          authorised = "Basic " <> Base.encode64("opencode:" <> File.read!(state.password))

          if get_req_header(conn, "authorization") == [authorised],
            do: answer(conn.request_path, state),
            else: {{401, %{}}, state}
        end)

      send_resp(conn, status, Jason.encode!(body))
    end

    # Each read takes the next of the answers given, the last one for good.
    defp answer(path, state) do
      [next | rest] = state[path]
      state = %{state | path => if(rest == [], do: [next], else: rest)}
      state = update_in(state.asked, &(&1 ++ [path]))

      case next do
        {:status, status} -> {{status, %{}}, state}
        data -> {{200, %{"data" => data}}, state}
      end
    end
  end

  describe "fetching the list" do
    setup do
      dir = Path.join(System.tmp_dir!(), "joseph-catalogue-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      command = Path.join(dir, "opencode")

      {:ok, agent} =
        Agent.start_link(fn ->
          %{
            :password => Path.join(dir, "password"),
            :asked => [],
            "/api/plugin" => [[%{"id" => "a"}]],
            "/api/model" => [@answer["data"]]
          }
        end)

      server = start_supervised!({Bandit, plug: {Stand, agent}, ip: {127, 0, 0, 1}, port: 0})
      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      stand_in(command, "http://127.0.0.1:#{port}")

      Application.put_env(:joseph, Joseph.Harness.OpenCode,
        command: command,
        settle_ms: 100,
        poll_ms: 10,
        timeout_ms: 2_000
      )

      Catalogue.forget()

      on_exit(fn ->
        Catalogue.forget()
        Application.delete_env(:joseph, Joseph.Harness.OpenCode)
        File.rm_rf!(dir)
      end)

      %{command: command, dir: dir, agent: agent}
    end

    defp stand_in(command, url) do
      dir = Path.dirname(command)

      File.write!(command, """
      #!/bin/sh
      echo "$*" > '#{dir}/args'
      pwd > '#{dir}/cwd'
      printf %s "$OPENCODE_PASSWORD" > '#{dir}/password'
      echo '{"url":"#{url}"}'
      cat > /dev/null
      touch '#{dir}/stopped'
      """)

      File.chmod!(command, 0o755)
    end

    defp serves(agent, path, answers), do: Agent.update(agent, &%{&1 | path => answers})

    defp asked(agent), do: Agent.get(agent, & &1.asked)

    defp kept_for, do: elem(:persistent_term.get({Catalogue, :models}), 2)

    # Makes the kept list old, as time would.
    defp expire do
      {at, models, ttl} = :persistent_term.get({Catalogue, :models})
      :persistent_term.put({Catalogue, :models}, {at - ttl - 1, models, ttl})
    end

    defp until(check, tries \\ 200) do
      cond do
        check.() -> :ok
        tries == 0 -> flunk("never happened")
        true -> Process.sleep(10) && until(check, tries - 1)
      end
    end

    defp model(id), do: %{"id" => id, "providerID" => "x", "variants" => [%{"id" => "high"}]}

    test "the server is run as --standalone runs it, and stopped", %{dir: dir} do
      assert [_, _, _] = Catalogue.models()
      assert kept_for() == :timer.hours(6)
      assert File.read!(Path.join(dir, "args")) == "serve --stdio --port 0\n"
      assert byte_size(File.read!(Path.join(dir, "password"))) >= 32
      until(fn -> File.exists?(Path.join(dir, "stopped")) end)
      refute_received _anything
    end

    test "the list is read once the plugins have loaded and it stays the same",
         %{agent: agent} do
      serves(agent, "/api/plugin", [[], [], [%{"id" => "a"}]])
      serves(agent, "/api/model", [[], [model("early")], [model("late")]])

      assert [%{id: "x/late", efforts: ["high"]}] = Catalogue.models()

      assert ["/api/plugin", "/api/plugin", "/api/plugin", "/api/model" | _] = asked(agent)
    end

    test "an empty list is a failure, logged and asked for again in minutes",
         %{agent: agent} do
      serves(agent, "/api/model", [[]])

      assert capture_log(fn -> assert Catalogue.models() == [] end) =~
               "OpenCode's model list could not be read (the list was empty)"

      assert kept_for() == :timer.minutes(5)

      # With no list to give, the next call after that waits for a new one.
      serves(agent, "/api/model", [[model("back")]])
      assert Catalogue.models() == []
      expire()
      assert [%{id: "x/back"}] = Catalogue.models()
    end

    test "the last good list stands when a later read is empty or fails", %{agent: agent} do
      serves(agent, "/api/model", [[model("good")]])
      assert [%{id: "x/good"}] = Catalogue.models()

      for failure <- [[], {:status, 500}] do
        serves(agent, "/api/model", [failure])
        expire()
        {old, _models, _ttl} = :persistent_term.get({Catalogue, :models})

        log =
          capture_log(fn ->
            assert [%{id: "x/good"}] = Catalogue.models()
            until(fn -> elem(:persistent_term.get({Catalogue, :models}), 0) > old end)
          end)

        assert kept_for() == :timer.minutes(5)

        assert log =~ "could not be read"
        assert [%{id: "x/good"}] = Catalogue.models()
      end
    end

    test "providers that never load, and a server that ends, are failures",
         %{agent: agent, command: command} do
      Application.put_env(:joseph, Joseph.Harness.OpenCode,
        command: command,
        poll_ms: 10,
        timeout_ms: 200
      )

      serves(agent, "/api/plugin", [[]])

      assert capture_log(fn -> assert Catalogue.models() == [] end) =~
               "its providers did not load in time"

      File.write!(command, "#!/bin/sh\necho 'key=sk-secret'\nexit 3\n")
      Catalogue.forget()
      log = capture_log(fn -> assert Catalogue.models() == [] end)
      assert log =~ "it exited with 3"
      refute log =~ "sk-secret"
    end

    @tag capture_log: true
    test "the password is not sent to an address off this machine", %{command: command} do
      stand_in(command, "http://192.0.2.1:9")

      Application.put_env(:joseph, Joseph.Harness.OpenCode, command: command, timeout_ms: 200)
      assert capture_log(fn -> assert Catalogue.models() == [] end) =~ "did not start in time"
    end

    test "OpenCode is run in a folder only the server's user can open", %{dir: dir} do
      assert [_ | _] = Catalogue.models()
      {:ok, private} = Joseph.Harness.OpenCode.command_dir()
      cwd = File.read!(Path.join(dir, "cwd")) |> String.trim()
      assert Path.expand(cwd) == Path.expand(private)
      assert File.stat!(private).mode |> Bitwise.band(0o777) == 0o700
    end

    @tag capture_log: true
    test "OpenCode is not run when its folder could be changed by others", %{dir: dir} do
      open = Path.join(dir, "open")
      File.mkdir_p!(open)
      File.chmod!(open, 0o777)
      paths = Application.fetch_env!(:joseph, :paths)
      Application.put_env(:joseph, :paths, Keyword.put(paths, :runtime, Path.join(open, "rt")))
      on_exit(fn -> Application.put_env(:joseph, :paths, paths) end)

      assert {:error, reason} = Joseph.Harness.OpenCode.command_dir()
      assert reason =~ "others can write to"
      assert Catalogue.models() == []
      refute File.exists?(Path.join(dir, "args"))
    end
  end
end
