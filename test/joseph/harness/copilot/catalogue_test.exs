defmodule Joseph.Harness.Copilot.CatalogueTest do
  # The catalogue is kept in :persistent_term and the command in the
  # application's environment, so these run one at a time.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Joseph.Harness.Copilot.{Catalogue, Headless}

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-catalogue-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    answer =
      Headless.frame(%{
        jsonrpc: "2.0",
        id: 1,
        result: %{"models" => [%{"id" => "gpt-5.6-luna", "supportedReasoningEfforts" => ["low"]}]}
      })

    File.write!(Path.join(dir, "answer"), answer)

    # A stand-in for the headless server that counts how often it is
    # started and takes a moment to answer, as the real one does.
    command = Path.join(dir, "copilot")

    File.write!(command, """
    #!/bin/sh
    [ "$1" = help ] && exit 1
    echo started >> '#{dir}/calls'
    sleep 0.3
    cat '#{dir}/answer'
    exec cat > /dev/null
    """)

    File.chmod!(command, 0o755)
    Application.put_env(:joseph, Joseph.Harness.Copilot, command: command)
    Catalogue.forget()

    on_exit(fn ->
      Catalogue.forget()
      Application.delete_env(:joseph, Joseph.Harness.Copilot)
      File.rm_rf!(dir)
    end)

    %{dir: dir}
  end

  defp calls(dir) do
    case File.read(Path.join(dir, "calls")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      _ -> 0
    end
  end

  defp at_once(n, fun) do
    1..n |> Enum.map(fn _ -> Task.async(fun) end) |> Enum.map(&Task.await(&1, 10_000))
  end

  test "callers that find no list wait for one fetch", %{dir: dir} do
    results = at_once(10, &Catalogue.models/0)

    assert Enum.uniq(results) == [[%{id: "gpt-5.6-luna", name: nil, efforts: ["low"]}]]
    assert calls(dir) == 1
  end

  test "a stale list is fetched again once, however many ask meanwhile", %{dir: dir} do
    stale = System.monotonic_time(:millisecond) - :timer.hours(7)
    :persistent_term.put({Catalogue, :models}, {stale, [%{id: "old", name: nil, efforts: []}], 1})

    # Every caller gets the old list at once while it is fetched.
    assert Enum.uniq(at_once(10, &Catalogue.models/0)) == [[%{id: "old", name: nil, efforts: []}]]

    Process.sleep(1_000)
    assert calls(dir) == 1
    assert [%{id: "gpt-5.6-luna"}] = Catalogue.models()
  end

  test "a caller that found the list stale fetches nothing once it has been fetched again",
       %{dir: dir} do
    key = {Catalogue, :models}
    stale = System.monotonic_time(:millisecond) - :timer.hours(7)
    :persistent_term.put(key, {stale, [%{id: "old", name: nil, efforts: []}], 1})

    # The first caller's refresh fetches the list and stores it.
    assert :ok = Catalogue.refresh(stale)
    assert calls(dir) == 1
    assert [%{id: "gpt-5.6-luna"}] = Catalogue.models()

    # A second caller saw the stale list before that store, and its
    # refresh starts only now, once the first has let go of the lock.
    assert :ok = Catalogue.refresh(stale)
    assert calls(dir) == 1
  end

  test "the server's error is masked and cut short in the log" do
    secret = "ghp_" <> String.duplicate("A", 36)

    reason = Catalogue.reason({:ok, [{:error, "Bad credentials: token=#{secret}"}]})
    refute reason =~ secret
    assert reason =~ "[redacted]"

    assert String.length(Catalogue.reason({:ok, [{:error, String.duplicate("x", 5000)}]})) < 300
    assert Catalogue.reason({:error, :timeout}) == ":timeout"
    assert Catalogue.reason({:error, {:exited, 1}}) == "exited with 1"
  end

  test "a list that cannot be read is logged without what the server said", %{dir: dir} do
    secret = "ghp_" <> String.duplicate("B", 36)

    File.write!(
      Path.join(dir, "answer"),
      Headless.frame(%{jsonrpc: "2.0", id: 1, error: %{code: 1, message: "token=#{secret}"}})
    )

    log = capture_log(fn -> Catalogue.models() end)
    assert log =~ "model list could not be read"
    refute log =~ secret
  end
end
