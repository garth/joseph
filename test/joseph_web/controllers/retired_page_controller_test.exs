defmodule JosephWeb.RetiredPageControllerTest do
  use ExUnit.Case, async: true

  doctest JosephWeb.RetiredPageController

  alias JosephWeb.RetiredPageController

  test "overlay_path/3 keeps every parameter or only the renamed ones" do
    assert RetiredPageController.overlay_path("usage", %{"x" => "1"}, %{}) == "/?usage=1"

    assert RetiredPageController.overlay_path("settings", %{"settings" => "0", "a" => "b"}, :all) ==
             "/?settings=1&a=b"

    assert RetiredPageController.overlay_path(
             "memory",
             %{"scope" => "", "file" => "a b.md"},
             %{"scope" => "memory_scope", "file" => "memory_file"}
           ) == "/?memory=1&memory_file=a+b.md"
  end
end
