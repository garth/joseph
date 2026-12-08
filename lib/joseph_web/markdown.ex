defmodule JosephWeb.Markdown do
  @moduledoc """
  Turns Markdown that an agent wrote into HTML that is safe to show.

  The text comes from a model, which may be repeating something it read in
  a file or a web page, so nothing in it is trusted. Only the elements
  listed here are produced. Any other HTML in the text is shown as the
  characters it was written with, and a link is kept only when it goes to
  an `http`, `https` or `mailto` address.
  """

  @blocks ~w(p ul ol li blockquote pre h1 h2 h3 h4 h5 h6 table thead tbody tr th td)
  @inline ~w(strong em del code)
  @void ~w(br hr)

  @doc "Renders `text` as HTML, marked safe for a template."
  def to_html(text) when is_binary(text) do
    html =
      case EarmarkParser.as_ast(text, gfm: true, breaks: true) do
        {:ok, ast, _messages} -> render(ast)
        {:error, ast, _messages} -> render(ast)
      end

    {:safe, html}
  rescue
    # A text the parser cannot take is shown as it is.
    _error -> {:safe, ["<p>", escape(text), "</p>"]}
  end

  def to_html(_text), do: {:safe, ""}

  defp render(nodes) when is_list(nodes), do: Enum.map(nodes, &render/1)
  defp render(text) when is_binary(text), do: escape(text)

  defp render({tag, _attrs, _children, _meta}) when tag in @void, do: ["<", tag, ">"]

  defp render({tag, _attrs, children, _meta}) when tag in @blocks or tag in @inline,
    do: ["<", tag, ">", render(children), "</", tag, ">"]

  defp render({"a", attrs, children, _meta}) do
    case safe_link(attrs) do
      nil ->
        render(children)

      href ->
        [
          ~s(<a href="),
          escape(href),
          ~s(" target="_blank" rel="noopener noreferrer nofollow">),
          render(children),
          "</a>"
        ]
    end
  end

  # Anything else, including HTML written into the text, keeps its words
  # and loses its element.
  defp render({_tag, _attrs, children, _meta}), do: render(children)
  defp render(_other), do: []

  defp safe_link(attrs) do
    with {"href", href} <- List.keyfind(attrs, "href", 0),
         %URI{scheme: scheme} when scheme in ["http", "https", "mailto"] <-
           URI.parse(String.trim(href)) do
      href
    else
      _ -> nil
    end
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
