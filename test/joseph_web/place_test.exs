defmodule JosephWeb.PlaceTest do
  use ExUnit.Case, async: true

  alias JosephWeb.Place

  # A socket as `mount/3` has it when a page joins with these connect
  # parameters.
  defp joining(params),
    do: %Phoenix.LiveView.Socket{transport_pid: self(), private: %{connect_params: params}}

  defp read(place, page), do: Place.read(joining(%{"place" => place}), page)

  test "reads back what it wrote, for the page that wrote it" do
    socket = joining(%{})

    place = Place.attr(socket, :dashboard, "3f2a", 412)
    assert place == "dashboard:3f2a:412"
    assert read(place, :dashboard) == {"3f2a", 412, false}
    assert read(place, :history) == nil

    # A page that held the end of its conversation says so.
    at_end = Place.attr(socket, :history, "3f2a", 412, true)
    assert at_end == "history:3f2a:412:end"
    assert read(at_end, :history) == {"3f2a", 412, true}

    assert read(Place.attr(socket, :history, "3f2a", 412, false), :history) ==
             {"3f2a", 412, false}
  end

  test "writes nothing for a page that is not connected, or holds no message" do
    assert Place.attr(%Phoenix.LiveView.Socket{}, :dashboard, "3f2a", 412) == nil
    assert Place.attr(joining(%{}), :dashboard, "3f2a", nil) == nil
    assert Place.attr(joining(%{}), :dashboard, nil, 412) == nil
  end

  test "takes no number that the database could not hold" do
    # Review of #299, point 1: SQLite's numbers are signed and 64 bits
    # wide, and a query with a larger one fails.
    largest = 9_223_372_036_854_775_807

    for page <- [:dashboard, :history] do
      assert read("#{page}:3f2a:#{largest}", page) == {"3f2a", largest, false}
      assert read("#{page}:3f2a:#{largest + 1}", page) == nil
      assert read("#{page}:3f2a:99999999999999999999999999", page) == nil
      assert read("#{page}:3f2a:0", page) == nil
      assert read("#{page}:3f2a:-4", page) == nil
    end
  end

  test "takes nothing that it would not have written" do
    for place <- [
          nil,
          412,
          %{"dashboard" => 412},
          "",
          "dashboard",
          "dashboard:3f2a",
          "dashboard:3f2a:412; drop",
          "dashboard:3f2a:412:",
          "dashboard:3f2a:412:start",
          "dashboard:3f2a:412:end:end",
          "dashboard:3f2a:412:" <> String.duplicate("e", 100)
        ] do
      assert read(place, :dashboard) == nil
    end

    assert Place.read(joining(%{}), :dashboard) == nil
  end
end
