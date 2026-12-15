defmodule JosephWeb.OverlayComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias JosephWeb.OverlayComponents

  defp draw(attrs) do
    assigns = Map.merge(%{back: nil, back_focus: nil, status: :none}, attrs)

    ~H"""
    <OverlayComponents.overlay
      name="things"
      open={true}
      target="#things-menu"
      title="Things"
      icon="hero-light-bulb"
      close_label="Close things"
      back={@back}
      back_focus={@back_focus}
      status={@status}
    >
      <:summary>Two things</:summary>
      <p>Body</p>
    </OverlayComponents.overlay>
    """
    |> rendered_to_string()
    |> String.replace(~r{</?template[^>]*>}, "")
    |> LazyHTML.from_fragment()
  end

  defp found(html, selector), do: LazyHTML.query(html, selector) |> Enum.count()

  test "a list has its icon and no back button or status line" do
    html = draw(%{})
    assert found(html, "#things-back") == 0
    assert found(html, "#things-status") == 0
    assert found(html, "#things-head .bg-fill") == 1
  end

  test "a detail view has a back button that sends back, with its layer hook" do
    html = draw(%{back: "Back to the list", back_focus: "things-entry-a"})
    [button] = html |> LazyHTML.query("#things-back") |> Enum.to_list()
    assert LazyHTML.attribute(button, "aria-label") == ["Back to the list"]
    assert LazyHTML.attribute(button, "phx-hook") == ["OverlayBack"]
    assert LazyHTML.attribute(button, "data-return") == ["things-entry-a"]
    assert LazyHTML.attribute(button, "data-panel") == ["things-panel"]
    assert hd(LazyHTML.attribute(button, "phx-click")) =~ "\"back\""
    # The icon makes way for the button.
    assert found(html, "#things-head .bg-fill") == 0
  end

  test "the status line says what an action did, in the fixed header" do
    assert found(draw(%{status: nil}), "#things-head #things-status[role=status]") == 1

    html = draw(%{status: {:error, "Not saved."}})
    [line] = html |> LazyHTML.query("#things-status") |> Enum.to_list()
    assert LazyHTML.text(line) =~ "Not saved."
    assert LazyHTML.attribute(line, "data-tone") == ["error"]
  end

  test "Esc goes back from a detail view and closes the list" do
    back =
      inspect(OverlayComponents.root_attrs(true, "#t", "Back to the list")["phx-window-keydown"])

    assert back =~ "back"
    # It says which step it was sent from, as the back button does.
    assert back =~ "Back to the list"

    assert OverlayComponents.root_attrs(true, "#t")["phx-window-keydown"]
           |> inspect() =~ "close"

    refute OverlayComponents.root_attrs(false, "#t", "Back to the list")["phx-window-keydown"]
  end

  test "say/3 keeps the status for the line" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}
    assert OverlayComponents.say(socket, :info, "Saved.").assigns.status == {:info, "Saved."}
  end
end
