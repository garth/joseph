defmodule JosephWeb.OverlayHelpers do
  @moduledoc """
  Looks inside an overlay of `JosephWeb.OverlayComponents`. LiveViewTest
  cannot query inside a portal with `element/2`, so the portal is
  rendered and its `<template>` unwrapped, and events go to the
  component with `with_target/2`.
  """

  import Phoenix.LiveViewTest

  @doc "What the overlay `name`'s portal holds, as a LazyHTML document."
  def panel(view, name) do
    view
    |> element("##{name}-portal")
    |> render()
    |> String.replace(~r{</?template[^>]*>}, "")
    |> LazyHTML.from_fragment()
  end

  @doc "Whether the overlay holds an element that `selector` finds."
  def found?(view, name, selector),
    do: view |> panel(name) |> LazyHTML.query(selector) |> Enum.any?()

  @doc "The text of what `selector` finds in the overlay, white space folded."
  def text(view, name, selector) do
    view
    |> panel(name)
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  @doc "Sends `event` to the component with the DOM id `target`."
  def push_to(view, target, event, params \\ %{}) do
    view |> with_target(target) |> render_click(event, params)
    view
  end
end
