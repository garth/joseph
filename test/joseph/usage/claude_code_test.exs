defmodule Joseph.Usage.ClaudeCodeTest do
  use ExUnit.Case, async: true

  alias Joseph.Usage.ClaudeCode

  @now ~U[2026-12-11 12:00:00Z]

  defp status(dir, session, text) do
    path = Path.join([dir, session, "status-line.json"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    path
  end

  @rate_limits ~s({"rate_limits":{"five_hour":{"used_percentage":12.5,"resets_at":1797020000},"seven_day":{"used_percentage":67,"resets_at":1797300000}}})

  describe "status_line/2" do
    test "reads both windows" do
      assert {:ok, reading} = ClaudeCode.status_line(Jason.decode!(@rate_limits), @now)
      assert reading.source == "status_line"
      refute Map.has_key?(reading, :account)

      assert [
               %{window: "five_hour", percent: 12.5, minutes: 300, resets_at: five},
               %{window: "seven_day", percent: 67.0, minutes: 10_080}
             ] = reading.windows

      assert five == DateTime.from_unix!(1_797_020_000)
    end

    test "leaves out a window that is not running" do
      input = %{"rate_limits" => %{"five_hour" => nil, "seven_day" => %{"used_percentage" => 5}}}

      assert {:ok, %{windows: [%{window: "seven_day", resets_at: nil}]}} =
               ClaudeCode.status_line(input, @now)
    end

    test "fails closed on anything malformed" do
      for input <- [
            %{},
            %{"rate_limits" => %{}},
            %{"rate_limits" => []},
            %{"rate_limits" => %{"something_new" => %{"used_percentage" => 3}}},
            %{"rate_limits" => %{"five_hour" => %{"used_percentage" => "12"}}},
            %{"rate_limits" => %{"five_hour" => %{"used_percentage" => -1}}},
            %{
              "rate_limits" => %{"five_hour" => %{"used_percentage" => 1, "resets_at" => "soon"}}
            },
            # One good window does not carry a bad one.
            %{
              "rate_limits" => %{
                "five_hour" => %{"used_percentage" => 1},
                "seven_day" => %{"used" => 2}
              }
            }
          ] do
        assert ClaudeCode.status_line(input, @now) == {:error, :unexpected_shape}, inspect(input)
      end
    end
  end

  describe "read_status_lines/1" do
    @tag :tmp_dir
    test "takes the newest file and closes it to others", %{tmp_dir: dir} do
      old = status(dir, "a", ~s({"rate_limits":{"five_hour":{"used_percentage":1}}}))
      File.touch!(old, 1_797_000_000)
      new = status(dir, "b", ~s({"rate_limits":{"five_hour":{"used_percentage":2}}}))
      File.chmod!(new, 0o644)
      File.touch!(new, 1_797_000_100)

      assert {:ok, %{observed_at: at, windows: [%{percent: 2.0}]}} =
               ClaudeCode.read_status_lines(dir)

      assert at == DateTime.from_unix!(1_797_000_100)
      assert File.stat!(new).mode |> Bitwise.band(0o777) == 0o600
    end

    @tag :tmp_dir
    test "reports a failed command and a malformed file", %{tmp_dir: dir} do
      assert ClaudeCode.read_status_lines(dir) == :none

      file = status(dir, "a", "{not json")
      assert ClaudeCode.read_status_lines(dir) == {:error, :not_json}

      File.touch!(file, 1_797_000_000)
      error = Path.join([dir, "b", "status-line.error"])
      File.mkdir_p!(Path.dirname(error))
      File.write!(error, "jq\n")
      File.touch!(error, 1_797_000_100)
      assert ClaudeCode.read_status_lines(dir) == {:error, :status_command_failed}
    end
  end

  describe "status_line_command/2" do
    @describetag :jq
    @describetag :tmp_dir

    defp run(command, input) do
      {_out, 0} =
        System.cmd("sh", ["-c", "printf '%s' \"$1\" | sh -c \"$2\"", "sh", input, command])
    end

    test "keeps only rate_limits, in a file for the owner alone", %{tmp_dir: root} do
      dir = Path.join(root, "session")
      File.mkdir_p!(dir)
      command = ClaudeCode.status_line_command(dir, System.find_executable("jq"))

      input =
        Jason.encode!(%{
          "session_id" => "secret-ish",
          "transcript_path" => "/somewhere",
          "rate_limits" => Jason.decode!(@rate_limits)["rate_limits"]
        })

      run(command, input)
      file = Path.join(dir, "status-line.json")
      assert Jason.decode!(File.read!(file)) == Jason.decode!(@rate_limits)
      assert File.stat!(file).mode |> Bitwise.band(0o777) == 0o600

      # An unchanged file left open by an older command is closed, and
      # touched, so its time says the figures are still current.
      File.chmod!(file, 0o644)
      File.touch!(file, System.os_time(:second) - 3600)
      run(command, input)
      assert File.stat!(file).mode |> Bitwise.band(0o777) == 0o600
      assert_in_delta File.stat!(file, time: :posix).mtime, System.os_time(:second), 5

      assert {:ok, %{observed_at: seen}} = ClaudeCode.read_status_lines(root)
      assert_in_delta DateTime.to_unix(seen), System.os_time(:second), 5

      # Input with no figures leaves the file as it was.
      run(command, ~s({"session_id":"x"}))
      assert File.exists?(file)

      # Input jq cannot read removes the file and leaves an error.
      run(command, "{broken")
      refute File.exists?(file)
      assert File.exists?(Path.join(dir, "status-line.error"))
      assert ClaudeCode.read_status_lines(root) == {:error, :status_command_failed}
    end

    test "is nil without jq", %{tmp_dir: dir} do
      assert ClaudeCode.status_line_command(dir, nil) == nil
    end
  end
end
