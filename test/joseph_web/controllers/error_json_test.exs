defmodule JosephWeb.ErrorJSONTest do
  # Rendering needs no database and no login.
  use ExUnit.Case, async: true

  test "renders 404" do
    assert JosephWeb.ErrorJSON.render("404.json", %{}) == %{errors: %{detail: "Not Found"}}
  end

  test "renders 500" do
    assert JosephWeb.ErrorJSON.render("500.json", %{}) ==
             %{errors: %{detail: "Internal Server Error"}}
  end
end
