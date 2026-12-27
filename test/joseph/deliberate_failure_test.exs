defmodule Joseph.DeliberateFailureTest do
  use ExUnit.Case, async: true

  test "fails on purpose, to show that CI goes red" do
    assert 1 == 2
  end
end
