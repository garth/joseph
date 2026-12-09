defmodule JosephWeb.Markdown do
  @moduledoc """
  Turns Markdown that an agent wrote into HTML that is safe to show.

  The text comes from a model, which may be repeating something it read in
  a file or a web page, so nothing in it is trusted. Only the elements
  listed here are produced. Any other HTML in the text is shown as the
  characters it was written with, and a link is kept only when it goes to
  an `http`, `https` or `mailto` address.

  Files that a task has put out (`Joseph.Files`) get more: a picture among
  them is shown in place and opens full screen over the page
  (`JosephWeb.JosephComponents.image_viewer/1`), as does a link to one, a
  page or document opens in a new tab, and any other file is offered as a
  download.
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
    href = attr(attrs, "href")

    cond do
      file = own_file(href) -> file_link(file, render(children))
      link = safe_link(href) -> external_link(link, render(children))
      true -> render(children)
    end
  end

  # A picture is loaded by the browser as soon as it is shown, so only
  # pictures from a task's files area are shown. One from anywhere else
  # would tell that place the message had been read, and could carry
  # anything in its address; it becomes an ordinary link.
  defp render({"img", attrs, _children, _meta}) do
    src = attr(attrs, "src")
    alt = attr(attrs, "alt") || ""

    cond do
      file = own_file(src) ->
        # The link opens the picture over the page, in the same window (the
        # ImageViewer hook). Without the hook it is a plain link to the file.
        # A picture with no description would leave the link without a name.
        [
          ~s(<a class="file-image" href="),
          escape(file),
          ~s(" aria-haspopup="dialog"),
          if(String.trim(alt) == "", do: ~s( aria-label="Image"), else: ""),
          ~s(><img src="),
          escape(file),
          ~s(" alt="),
          escape(alt),
          ~s(" loading="lazy"></a>)
        ]

      link = safe_link(src) ->
        external_link(link, escape(if(alt == "", do: link, else: alt)))

      true ->
        escape(alt)
    end
  end

  # Anything else, including HTML written into the text, keeps its words
  # and loses its element.
  defp render({_tag, _attrs, children, _meta}), do: render(children)
  defp render(_other), do: []

  defp external_link(href, inner) do
    [
      ~s(<a href="),
      escape(href),
      ~s(" target="_blank" rel="noopener noreferrer nofollow">),
      inner,
      "</a>"
    ]
  end

  # A link to a picture opens it over the page, as a picture shown in place
  # does. Any other file a browser can show opens in a new tab, and the
  # rest are offered as downloads.
  @pictures ~w(.png .jpg .jpeg .gif .webp .svg .avif)
  @shown ~w(.html .htm .pdf .txt .md .log .json .csv .xml .mp4 .webm .mp3 .wav)

  defp file_link(file, inner) do
    extension = String.downcase(Path.extname(file))

    cond do
      # The ImageViewer hook takes a plain click. Without the hook, and on a
      # click the hook leaves alone, the link opens the file in a new tab.
      extension in @pictures ->
        [
          ~s(<a class="file-view" href="),
          escape(file),
          ~s(" target="_blank" rel="noopener" aria-haspopup="dialog">),
          inner,
          "</a>"
        ]

      extension in @shown ->
        [
          ~s(<a class="file-open" href="),
          escape(file),
          ~s(" target="_blank" rel="noopener">),
          inner,
          "</a>"
        ]

      true ->
        [
          ~s(<a class="file-download" href="),
          escape(file <> "?download=1"),
          ~s(" download>),
          inner,
          "</a>"
        ]
    end
  end

  # The address of a file in a task's files area, as a path on this
  # server, or nil. An address on the app's own host is cut down to its
  # path, so that it works by whichever name the browser reached the app.
  defp own_file(nil), do: nil

  defp own_file(address) do
    uri = URI.parse(String.trim(address))
    own_host? = uri.host == nil or uri.host == JosephWeb.Endpoint.config(:url)[:host]

    with true <- own_host? and uri.scheme in [nil, "http", "https"],
         "/files/" <> rest <- uri.path || "",
         [session_id, _file | _] <- String.split(rest, "/"),
         {:ok, _} <- Ecto.UUID.cast(session_id),
         false <- String.contains?(rest, "..") do
      uri.path
    else
      _ -> nil
    end
  end

  defp attr(attrs, name) do
    case List.keyfind(attrs, name, 0) do
      {^name, value} when is_binary(value) -> value
      _ -> nil
    end
  end

  defp safe_link(nil), do: nil

  defp safe_link(href) do
    case URI.parse(String.trim(href)) do
      %URI{scheme: scheme} when scheme in ["http", "https", "mailto"] -> href
      _ -> nil
    end
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
