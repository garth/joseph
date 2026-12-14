defmodule JosephWeb.WidgetFormatTest do
  use ExUnit.Case, async: true

  import JosephWeb.WidgetComponents, only: [format: 2]

  test "a negative figure keeps its sign, even below 1" do
    assert format(-0.35, %{"decimals" => 1}) == "-0.4"
    assert format(-0.5, %{}) == "-0.5"
    assert format(-0.6, %{"decimals" => 1, "unit" => "kg"}) == "-0.6 kg"
    assert format(-1234.5, %{"decimals" => 2}) == "-1,234.50"
    assert format(-0.25, %{"format" => "percent", "decimals" => 1}) == "-25.0%"
    assert format(-3, %{}) == "-3"
  end

  test "a negative figure that rounds to nothing has no sign" do
    assert format(-0.04, %{"decimals" => 1}) == "0.0"
    assert format(-0.001, %{}) == "0"
  end
end
