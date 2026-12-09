defmodule JosephWeb.AssetsTest do
  @moduledoc """
  Runs the JavaScript tests in `assets/test` with node's own test runner.
  They are left out when node is not installed (`test/test_helper.exs`).
  """
  use ExUnit.Case, async: true

  @moduletag :node

  test "the JavaScript tests pass" do
    assets = Path.expand("../../assets", __DIR__)

    {output, status} =
      System.cmd("node", ["--test", "test/"], cd: assets, stderr_to_stdout: true)

    assert status == 0, output
  end
end
