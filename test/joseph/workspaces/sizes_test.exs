defmodule Joseph.Workspaces.SizesTest do
  # Each test starts a size server of its own, so they can run side by side.
  use ExUnit.Case, async: true

  alias Joseph.Workspaces.Sizes

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-sizes-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  # A server whose measurements are counted and answered by `answer`, and
  # held until the test lets them go when `hold` is true.
  defp start_server(opts) do
    test = self()
    name = :"sizes_#{System.unique_integer([:positive])}"
    hold = Keyword.get(opts, :hold, false)
    answer = Keyword.get(opts, :answer, fn _path -> {:ok, 4096, false} end)

    measure = fn path ->
      send(test, {:measuring, path, self()})

      if hold do
        receive do
          :go -> :ok
        end
      end

      answer.(path)
    end

    start_supervised!(
      {Sizes,
       Keyword.merge([name: name, measure: measure, max_age: 60_000, max_jobs: 2], opts)
       |> Keyword.drop([:hold, :answer])}
    )

    Sizes.subscribe()
    name
  end

  describe "measure/2" do
    test "gives the size on disk of a folder", %{root: root} do
      File.write!(Path.join(root, "a.bin"), :binary.copy("x", 200_000))
      File.mkdir_p!(Path.join(root, "sub"))
      File.write!(Path.join(root, "sub/b.bin"), :binary.copy("y", 100_000))

      assert {:ok, bytes, false} = Sizes.measure(root)
      # Blocks on disk: at least what was written, and not wildly more.
      assert bytes >= 300_000
      assert bytes < 1_000_000
    end

    test "does not follow a link out of the folder", %{root: root} do
      workspace = Path.join(root, "workspace")
      outside = Path.join(root, "outside")
      File.mkdir_p!(workspace)
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "big.bin"), :binary.copy("z", 2_000_000))
      File.ln_s!(outside, Path.join(workspace, "link"))
      File.ln_s!(Path.join(outside, "big.bin"), Path.join(workspace, "file-link"))

      assert {:ok, bytes, false} = Sizes.measure(workspace)
      assert bytes < 100_000
    end

    test "refuses a path that is itself a link, and one that is not there", %{root: root} do
      File.mkdir_p!(Path.join(root, "real"))
      File.ln_s!(Path.join(root, "real"), Path.join(root, "alias"))

      assert Sizes.measure(Path.join(root, "alias")) == {:error, :symlink}
      assert Sizes.measure(Path.join(root, "gone")) == {:error, :missing}
    end

    test "counts what it can read and marks the figure partial", %{root: root} do
      locked = Path.join(root, "locked")
      File.mkdir_p!(Path.join(locked, "inside"))
      File.write!(Path.join(locked, "inside/file"), "secret")
      File.write!(Path.join(root, "readable.bin"), :binary.copy("r", 50_000))
      File.chmod!(locked, 0o000)
      on_exit(fn -> File.chmod(locked, 0o700) end)

      # A root user reads everything, so there is nothing partial to see.
      case File.ls(locked) do
        {:ok, _} ->
          :ok

        {:error, :eacces} ->
          assert {:ok, bytes, true} = Sizes.measure(root)
          assert bytes > 0
      end
    end
  end

  describe "the cache" do
    test "a refresh answers at once and the figure follows" do
      name = start_server(hold: true)

      measuring = Sizes.refresh(["/w/one", "/w/two"], name: name)
      assert measuring == MapSet.new(["/w/one", "/w/two"])
      assert Sizes.lookup(["/w/one"], name) == %{}

      assert_receive {:measuring, "/w/one", pid}
      send(pid, :go)
      assert_receive {:workspace_size, "/w/one", %{bytes: 4096, partial: false, error: nil}}
      assert %{"/w/one" => %{bytes: 4096}} = Sizes.lookup(["/w/one", "/w/two"], name)

      assert_receive {:measuring, "/w/two", pid}
      send(pid, :go)
      assert_receive {:workspace_size, "/w/two", _size}
    end

    test "a fresh figure is not measured again until it is stale or forced" do
      name = start_server(max_age: 60_000)

      Sizes.refresh(["/w/a"], name: name)
      assert_receive {:workspace_size, "/w/a", _size}
      assert_receive {:measuring, "/w/a", _pid}

      assert Sizes.refresh(["/w/a"], name: name) == MapSet.new()
      refute_receive {:measuring, "/w/a", _pid}, 50

      assert Sizes.refresh(["/w/a"], name: name, force: true) == MapSet.new(["/w/a"])
      assert_receive {:measuring, "/w/a", _pid}
      assert_receive {:workspace_size, "/w/a", _size}
    end

    test "a figure older than max_age is measured again" do
      name = start_server(max_age: 0)

      Sizes.refresh(["/w/a"], name: name)
      assert_receive {:workspace_size, "/w/a", _size}
      assert Sizes.refresh(["/w/a"], name: name) == MapSet.new(["/w/a"])
      assert_receive {:workspace_size, "/w/a", _size}
    end

    test "a path being measured is not measured twice, and max_jobs run at once" do
      name = start_server(hold: true, max_jobs: 1)

      Sizes.refresh(["/w/a", "/w/b"], name: name)
      assert Sizes.refresh(["/w/a", "/w/b"], name: name) == MapSet.new(["/w/a", "/w/b"])

      assert_receive {:measuring, "/w/a", pid}
      refute_receive {:measuring, _path, _pid}, 50
      send(pid, :go)

      assert_receive {:measuring, "/w/b", pid}
      send(pid, :go)
      assert_receive {:workspace_size, "/w/b", _size}
      refute_receive {:measuring, _path, _pid}, 50
    end

    test "a failure or a crash is kept as an error, not a figure" do
      name =
        start_server(
          answer: fn
            "/w/gone" -> {:error, :missing}
            "/w/crash" -> exit(:boom)
          end
        )

      Sizes.refresh(["/w/gone", "/w/crash"], name: name)
      assert_receive {:workspace_size, "/w/gone", %{bytes: nil, error: :missing}}
      assert_receive {:workspace_size, "/w/crash", %{bytes: nil, error: :failed}}
    end

    @tag :capture_log
    test "a refresh when the server is not there answers with nothing measuring" do
      assert Sizes.refresh(["/w/a"], name: :no_such_sizes_server) == MapSet.new()
      assert Sizes.lookup(["/w/a"], :no_such_sizes_server) == %{}
    end
  end
end
