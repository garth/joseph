defmodule JosephWeb.AssetsTest do
  @moduledoc """
  Runs the JavaScript tests in `assets/test` with node's own test runner.
  They are left out when node is not installed (`test/test_helper.exs`).
  """
  use ExUnit.Case, async: true

  @moduletag :node

  # Node runs the files side by side and the tests of one file in turn. The
  # longest, quick_dom.test.mjs, waits out real countdowns and starts a
  # Chromium for each test, which takes over a minute; ExUnit allows one.
  @tag timeout: :timer.minutes(5)
  test "the JavaScript tests pass" do
    assets = Path.expand("../../assets", __DIR__)

    {output, status} =
      System.cmd("node", ["--test", "test/"], cd: assets, stderr_to_stdout: true)

    assert status == 0, output
  end
end
