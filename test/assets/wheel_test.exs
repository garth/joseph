defmodule Joseph.Assets.WheelTest do
  # The wheel arithmetic of the terminal is JavaScript with no browser in
  # it, so Node.js can test it. The tests are in assets/test.
  use ExUnit.Case, async: true

  @moduletag :node

  test "the JavaScript tests of the terminal's wheel handling pass" do
    tests = Path.expand("../../assets/test/wheel_test.mjs", __DIR__)
    {output, status} = System.cmd("node", ["--test", tests], stderr_to_stdout: true)
    assert status == 0, output
  end
end
