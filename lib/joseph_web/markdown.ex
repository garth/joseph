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
  Markdown document opens in the document viewer
  (`JosephWeb.JosephComponents.markdown_viewer/1`), another page or
  document opens in a new tab, and any other file is offered as a
  download.

  `document/2` renders a Markdown file from a files area for that viewer.
  It is the same renderer, with three differences: a line break in a
  paragraph is not kept, headings carry anchors that the document's own
  `#` links reach, and a relative link or picture is taken from the
  document's folder.
  """

  alias JosephWeb.Markdown.Cache

  @blocks ~w(p ul ol li blockquote pre h1 h2 h3 h4 h5 h6 table thead tbody tr th td)
  @headings ~w(h1 h2 h3 h4 h5 h6)
  @inline ~w(strong em del code)
  @void ~w(br hr)

  # A heading's anchor in a document is its slug with this in front, so
  # that a heading can never take the id of something in the app.
  @anchor "md-"

  # The key of a render's budget in the process dictionary (`within/3`).
  @budget {__MODULE__, :budget}
  # The count of task list items in a render, for their ids.
  @tasks {__MODULE__, :tasks}

  # How much a render may write from the text, in bytes, before it stops.
  # A reference link names its address once and may use it any number of
  # times, so a short text could otherwise come out as gigabytes. The
  # budget is counted as the text and addresses are written, so a render
  # stops as soon as it is spent. What a render adds round them (the tags)
  # grows with the number of elements, which the size of the text bounds.
  @message_budget 2_000_000

  # How long a render may take, in milliseconds, and how large its heap may
  # grow, in words. EarmarkParser takes time that grows with the square of
  # the number of links in one paragraph: two thousand take it seconds, so
  # a document of a megabyte could keep it busy for minutes.
  @message_timeout 2_000
  @render_heap 32 * 1024 * 1024

  @doc """
  Renders `text` as HTML, marked safe for a template. A text that would
  come out too large, or take too long, is shown as it was written.

  The HTML of a text that rendered is kept (`JosephWeb.Markdown.Cache`),
  so a message is rendered once however often it is drawn. A render that
  failed is not kept, since one that ran out of time may do better later.
  """
  def to_html(text) when is_binary(text) do
    rendered =
      Cache.fetch(cache_key(text), fn ->
        within(@message_budget, @message_timeout, fn ->
          case EarmarkParser.as_ast(text, gfm: true, breaks: true) do
            {:ok, ast, _messages} -> render(ast, %{ids: :erlang.phash2(text)})
            {:error, ast, _messages} -> render(ast, %{ids: :erlang.phash2(text)})
          end
        end)
      end)

    case rendered do
      {:ok, html} -> {:safe, html}
      # A text the parser cannot take is shown as it is.
      _too_large_or_failed -> {:safe, ["<p>", escape(text), "</p>"]}
    end
  end

  def to_html(_text), do: {:safe, ""}

  # What a kept render is found by: a hash of the text and of the two
  # other things the HTML depends on. One is the app's own host, which
  # decides whether a link is to a file of a task (`own_file/1`). The other
  # is this module as compiled, so that a change to the renderer, which a
  # development server loads while it runs, is not answered from what the
  # old one wrote.
  defp cache_key(text) do
    host = to_string(JosephWeb.Endpoint.config(:url)[:host])
    :crypto.hash(:sha256, [__MODULE__.module_info(:md5), host, 0, text])
  end

  @doc """
  Renders a Markdown document from a task's files area, whose address on
  this server is `path` (`/files/<session id>/<path>`, encoded as in a
  link). Gives `{:ok, %{html: html, title: title}}`, with `title` the text
  of the first heading, or nil when there is none, or `{:error,
  :too_large}` when the HTML would be over `:max_bytes` (four megabytes
  unless given) or the render takes longer than `:timeout` (five seconds).
  The render stops as soon as it is over either.

  A relative link or picture is taken from the document's folder and kept
  only while it stays in the same task's files. A link to a heading of the
  document itself (`#heading`, or the document's own name with one) goes to
  that heading's anchor.
  """
  def document(text, path, opts \\ []) when is_binary(text) and is_binary(path) do
    max_bytes = Keyword.get(opts, :max_bytes, 4 * 1024 * 1024)

    rendered =
      within(max_bytes, Keyword.get(opts, :timeout, 5_000), fn ->
        ast =
          case EarmarkParser.as_ast(text, gfm: true, breaks: false) do
            {:ok, ast, _messages} -> ast
            {:error, ast, _messages} -> ast
          end

        {ast, _seen} = anchor_headings(ast, %{})
        context = %{doc: where(path), ids: :erlang.phash2(text)}
        html = render(ast, context)
        if IO.iodata_length(html) > max_bytes, do: throw({@budget, :spent})
        %{html: IO.iodata_to_binary(html), title: first_heading(ast)}
      end)

    case rendered do
      {:ok, document} ->
        {:ok, document}

      :too_large ->
        {:error, :too_large}

      :failed ->
        html = IO.iodata_to_binary(["<pre>", escape(text), "</pre>"])

        if byte_size(html) <= max_bytes,
          do: {:ok, %{html: html, title: nil}},
          else: {:error, :too_large}
    end
  end

  # Runs a render in a process of its own, with `bytes` to spend on what it
  # writes from the text (`escape/1` counts it), `timeout` milliseconds and
  # a heap of `@render_heap` words. Gives `{:ok, result}`, `:too_large`
  # when it reached a limit, or `:failed` when it raised. Public for the
  # test of the time limit, which gives it a render that never ends.
  @doc false
  def within(bytes, timeout, render) do
    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:max_heap_size, %{size: @render_heap, kill: true, error_logger: false})
        Process.put(@budget, bytes)
        Process.put(@tasks, 0)

        result =
          try do
            {:ok, render.()}
          catch
            :throw, {@budget, :spent} -> :too_large
            kind, _reason when kind in [:error, :exit] -> :failed
          end

        exit({:rendered, result})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> rendered(reason)
    after
      timeout ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, reason} -> rendered(reason)
        end
    end
  end

  # A render that was killed, by its heap limit or its time, was too large.
  defp rendered({:rendered, result}), do: result
  defp rendered(_killed), do: :too_large

  # Where a document is: its names, its task's session ID and its folder
  # as a path, for the relative addresses in it.
  defp where(path) do
    case resolve_path(path) do
      {:ok, ["files", session_id, _ | _] = segments} ->
        %{segments: segments, session: session_id, folder: Regex.replace(~r{[^/]*\z}, path, "")}

      _ ->
        %{segments: nil, session: nil, folder: nil}
    end
  end

  defp render(nodes, context) when is_list(nodes), do: Enum.map(nodes, &render(&1, context))
  defp render(text, _context) when is_binary(text), do: escape(text)

  defp render({tag, _attrs, _children, _meta}, _context) when tag in @void,
    do: ["<", tag, ">"]

  defp render({tag, _attrs, children, %{anchor: anchor}}, context) when tag in @headings,
    do: [~s(<#{tag} id="), escape(anchor), ~s(">), render(children, context), "</", tag, ">"]

  defp render({"li", _attrs, children, _meta}, context) do
    case task(children) do
      {done, rest} ->
        {label, rest} = task_label(rest, context)

        [
          ~s(<li class="task"><input type="checkbox" disabled),
          if(done, do: " checked", else: ""),
          label_attribute(label, done),
          "> ",
          render_label(label, context),
          render(rest, context),
          "</li>"
        ]

      nil ->
        ["<li>", render(children, context), "</li>"]
    end
  end

  # A column's alignment is the one style kept, as a class from a fixed set.
  defp render({tag, attrs, children, _meta}, context) when tag in ~w(th td) do
    class =
      case attr(attrs, "style") do
        "text-align: center;" -> ~s( class="align-center")
        "text-align: right;" -> ~s( class="align-right")
        _ -> ""
      end

    ["<", tag, class, ">", render(children, context), "</", tag, ">"]
  end

  # In a document a code block or a table may scroll sideways, so it takes
  # the focus, for the keyboard to scroll it.
  defp render({tag, _attrs, children, _meta}, %{doc: _} = context) when tag in ~w(pre table),
    do: ["<", tag, ~s( tabindex="0">), render(children, context), "</", tag, ">"]

  defp render({tag, _attrs, children, _meta}, context) when tag in @blocks or tag in @inline,
    do: ["<", tag, ">", render(children, context), "</", tag, ">"]

  defp render({"a", attrs, children, _meta}, context) do
    inner = render(children, context)

    case locate(attr(attrs, "href"), context) do
      {:file, file, fragment} -> file_link(file, fragment, inner)
      {:anchor, anchor} -> anchor_link(anchor, inner)
      {:external, link} -> external_link(link, inner)
      nil -> inner
    end
  end

  # A picture is loaded by the browser as soon as it is shown, so only
  # pictures from a task's files area are shown. One from anywhere else
  # would tell that place the message had been read, and could carry
  # anything in its address; it becomes an ordinary link.
  defp render({"img", attrs, _children, _meta}, context) do
    src = attr(attrs, "src")
    alt = attr(attrs, "alt") || ""

    case locate(src, context) do
      {:file, file, _fragment} ->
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

      {:external, link} ->
        external_link(link, escape(if(alt == "", do: link, else: alt)))

      _ ->
        escape(alt)
    end
  end

  # Anything else, including HTML written into the text, keeps its words
  # and loses its element.
  defp render({_tag, _attrs, children, _meta}, context), do: render(children, context)
  defp render(_other, _context), do: []

  # A list item that starts with `[ ]` or `[x]` is a task: a box, ticked or
  # not, that cannot be changed. In a loose list the words are in a
  # paragraph.
  defp task([text | rest]) when is_binary(text) do
    case Regex.run(~r/\A\[([ xX])\][ \t]+(.*)\z/s, text) do
      [_, mark, words] -> {mark != " ", [words | rest]}
      nil -> nil
    end
  end

  defp task([{"p", attrs, children, meta} | rest]) do
    case task(children) do
      {done, children} -> {done, [{"p", attrs, children, meta} | rest]}
      nil -> nil
    end
  end

  defp task(_children), do: nil

  # A task's box is named by the item's words: the paragraph that holds
  # them in a loose list, or the words and inline elements before any
  # block in a tight one. They get an id for `aria-labelledby`, made from
  # a hash of the whole text and the item's place in it. Two items can
  # share an id only in two copies of the same text, where the words are
  # the same; and no heading's anchor has a capital letter, so none can
  # take it.
  defp task_label([{"p", attrs, children, meta} | rest], context),
    do: {{:block, task_id(context), {"p", attrs, children, meta}}, rest}

  defp task_label(nodes, context) do
    {words, rest} = Enum.split_while(nodes, &inline?/1)

    if Enum.all?(words, &(is_binary(&1) and String.trim(&1) == "")),
      do: {nil, words ++ rest},
      else: {{:inline, task_id(context), words}, rest}
  end

  defp inline?(text) when is_binary(text), do: true
  defp inline?({tag, _attrs, _children, _meta}), do: tag not in @blocks
  defp inline?(_other), do: false

  defp task_id(context) do
    count = Process.get(@tasks, 0)
    Process.put(@tasks, count + 1)
    "mdTask-#{Map.get(context, :ids, 0)}-#{count}"
  end

  defp label_attribute(nil, true), do: ~s( aria-label="Done")
  defp label_attribute(nil, false), do: ~s( aria-label="Not done")
  defp label_attribute({_kind, id, _nodes}, _done), do: [~s( aria-labelledby="), id, ~s(")]

  defp render_label(nil, _context), do: []

  defp render_label({:inline, id, words}, context),
    do: [~s(<span id="), id, ~s(">), render(words, context), "</span>"]

  defp render_label({:block, id, {"p", _attrs, children, _meta}}, context),
    do: [~s(<p id="), id, ~s(">), render(children, context), "</p>"]

  defp external_link(href, inner) do
    [
      ~s(<a href="),
      escape(href),
      ~s(" target="_blank" rel="noopener noreferrer nofollow">),
      inner,
      "</a>"
    ]
  end

  # The document viewer moves to the heading itself, so the page's address
  # does not change.
  defp anchor_link(anchor, inner),
    do: [~s(<a class="doc-anchor" href="#), escape(anchor), ~s(">), inner, "</a>"]

  # A link to a picture opens it over the page, as a picture shown in place
  # does, and a Markdown document opens in the document viewer. Any other
  # file a browser can show opens in a new tab, and the rest are offered as
  # downloads.
  @pictures ~w(.png .jpg .jpeg .gif .webp .svg .avif)
  @documents ~w(.md .markdown)
  @shown ~w(.html .htm .pdf .txt .log .json .csv .xml .mp4 .webm .mp3 .wav)

  @doc "Whether `path` names a Markdown document, which the document viewer shows."
  def document?(path) when is_binary(path),
    do: String.downcase(Path.extname(path)) in @documents

  defp file_link(file, fragment, inner) do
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

      # The same with the MarkdownViewer hook. In a document, a link to a
      # heading of another document carries that heading's anchor, where
      # the viewer opens it.
      extension in @documents ->
        [
          ~s(<a class="file-markdown" href="),
          escape(file),
          if(fragment, do: escape("#" <> fragment), else: ""),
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

  # Where a link or a picture's address goes: `{:file, path, fragment}`
  # for a file in a task's files area, `{:anchor, id}` for a heading of the
  # document on show, `{:external, address}` for anywhere else that is
  # safe, or nil.
  defp locate(nil, _context), do: nil

  defp locate(address, %{doc: doc}) do
    uri = URI.parse(String.trim(address))

    if uri.scheme == nil and uri.host == nil do
      relative(uri, doc)
    else
      locate(address, %{})
    end
  rescue
    _error -> nil
  end

  defp locate(address, _context) do
    cond do
      file = own_file(address) -> file
      link = safe_link(address) -> {:external, link}
      true -> nil
    end
  end

  # A relative address in a document, taken from the document's folder.
  # One that climbs out of the task's files is dropped; a path from the top
  # of this server is judged as one in a message is. The path is resolved
  # here, as a browser would resolve it, and what goes out is the result.
  defp relative(%URI{path: path, fragment: fragment}, doc) do
    path = path || ""
    anchor = anchor(fragment)
    absolute? = String.starts_with?(path, "/")

    cond do
      path == "" ->
        if anchor, do: {:anchor, anchor}

      doc.segments == nil ->
        nil

      true ->
        with {:ok, segments} <- resolve_path(if(absolute?, do: path, else: doc.folder <> path)) do
          cond do
            segments == doc.segments and anchor != nil -> {:anchor, anchor}
            absolute? or in_task?(segments, doc) -> file_at(segments, anchor)
            true -> nil
          end
        end
    end
  end

  defp in_task?(["files", session_id, _ | _], %{session: session_id}), do: true
  defp in_task?(_segments, _doc), do: false

  # The address of a file in a task's files area, as a path on this
  # server, or nil. An address on the app's own host is cut down to its
  # path, so that it works by whichever name the browser reached the app.
  defp own_file(address) do
    uri = URI.parse(String.trim(address))
    own_host? = uri.host == nil or uri.host == JosephWeb.Endpoint.config(:url)[:host]

    with true <- own_host? and uri.scheme in [nil, "http", "https"],
         "/" <> _ <- uri.path || "",
         {:ok, segments} <- resolve_path(uri.path) do
      file_at(segments, anchor(uri.fragment))
    else
      _ -> nil
    end
  end

  # A file of a task's files area, by its names, as `{:file, path,
  # anchor}`: the path written out afresh, each name encoded, so that what
  # the browser is given is what was checked.
  defp file_at(["files", session_id, _ | _] = segments, anchor) do
    case Joseph.Files.session_id(session_id) do
      {:ok, _id} -> {:file, encode_path(segments), anchor}
      :error -> nil
    end
  end

  defp file_at(_segments, _anchor), do: nil

  # The names of an absolute path as a browser resolves it: each decoded,
  # and `.` and `..` taken out as RFC 3986 and the URL standard say,
  # however they were written (`%2e%2e` and `.%2E` are `..` to a
  # browser). `:error` for a path that climbs above the top, ends in a
  # folder, or holds a name a files area cannot have: an empty one, or one
  # with `/`, a backslash or NUL in it. A browser reads a backslash as `/`.
  defp resolve_path("/" <> path) do
    if String.contains?(path, "\\"), do: :error, else: resolve_names(String.split(path, "/"), [])
  end

  defp resolve_path(_path), do: :error

  defp resolve_names([name], names) do
    case percent_decode(name) do
      folder when folder in ["", ".", ".."] -> :error
      name -> if plain_name?(name), do: {:ok, Enum.reverse([name | names])}, else: :error
    end
  end

  defp resolve_names([name | rest], names) do
    case {percent_decode(name), names} do
      {".", _} -> resolve_names(rest, names)
      {"..", []} -> :error
      {"..", [_ | up]} -> resolve_names(rest, up)
      {"", _} -> :error
      {name, _} -> if plain_name?(name), do: resolve_names(rest, [name | names]), else: :error
    end
  end

  defp plain_name?(name), do: not String.contains?(name, ["/", "\\", <<0>>])

  # As a browser decodes a path: `%` and two hex digits are a byte, and a
  # `%` without them stays as it is.
  defp percent_decode(text),
    do:
      Regex.replace(~r/%([0-9A-Fa-f]{2})/, text, fn _, hex -> <<String.to_integer(hex, 16)>> end)

  defp encode_path(segments),
    do:
      "/" <>
        Enum.map_join(segments, "/", &URI.encode(&1, fn char -> URI.char_unreserved?(char) end))

  # A link's `#` part, as the anchor of a heading in a document.
  defp anchor(fragment) when fragment in [nil, ""], do: nil

  defp anchor(fragment) do
    words = percent_decode(fragment)
    if String.valid?(words), do: @anchor <> slug(words)
  end

  # Gives each heading its anchor, from its words as GitHub makes them, so
  # that the links a document was written with work. A slug met before
  # gets `-1`, `-2` and so on, skipping any taken already, as GitHub's
  # slugger does: `Part-1`, `Part` and `Part` are `part-1`, `part` and
  # `part-2`.
  defp anchor_headings(nodes, seen) when is_list(nodes),
    do: Enum.map_reduce(nodes, seen, &anchor_headings/2)

  defp anchor_headings({tag, attrs, children, meta}, seen) when tag in @headings do
    {anchor, seen} = children |> plain_text() |> slug() |> unique(seen)
    {{tag, attrs, children, Map.put(meta, :anchor, @anchor <> anchor)}, seen}
  end

  defp anchor_headings({tag, attrs, children, meta}, seen) do
    {children, seen} = anchor_headings(children, seen)
    {{tag, attrs, children, meta}, seen}
  end

  defp anchor_headings(other, seen), do: {other, seen}

  # `seen` holds every slug given and, for each one met again, the last
  # number tried after it.
  defp unique(base, seen) do
    case Map.fetch(seen, base) do
      {:ok, count} -> numbered(base, count + 1, seen)
      :error -> {base, Map.put(seen, base, 0)}
    end
  end

  defp numbered(base, count, seen) do
    candidate = "#{base}-#{count}"

    if Map.has_key?(seen, candidate),
      do: numbered(base, count + 1, seen),
      else: {candidate, seen |> Map.put(base, count) |> Map.put(candidate, 0)}
  end

  # The words of the document's first heading, wherever it is: one inside
  # a quote or a list counts too.
  defp first_heading(nodes) when is_list(nodes), do: Enum.find_value(nodes, &first_heading/1)

  defp first_heading({tag, _attrs, children, _meta}) when tag in @headings do
    case children |> plain_text() |> String.trim() do
      "" -> nil
      title -> String.slice(title, 0, 200)
    end
  end

  defp first_heading({_tag, _attrs, children, _meta}), do: first_heading(children)
  defp first_heading(_other), do: nil

  defp plain_text(nodes) when is_list(nodes), do: Enum.map_join(nodes, &plain_text/1)
  defp plain_text(text) when is_binary(text), do: text
  defp plain_text({_tag, _attrs, children, _meta}), do: plain_text(children)
  defp plain_text(_other), do: ""

  defp slug(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}\s_-]/u, "")
    |> String.trim()
    |> String.replace(~r/\s/u, "-")
  end

  defp attr(attrs, name) do
    case List.keyfind(attrs, name, 0) do
      {^name, value} when is_binary(value) -> value
      _ -> nil
    end
  end

  defp safe_link(href) do
    case URI.parse(String.trim(href)) do
      %URI{scheme: scheme} when scheme in ["http", "https", "mailto"] -> href
      _ -> nil
    end
  end

  # Everything a render writes from the text goes through here, so this is
  # where its budget is counted. The text is never shorter escaped, so one
  # too long is refused before it is escaped.
  defp escape(text) do
    spend(byte_size(text))
    escaped = text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
    spend(byte_size(escaped) - byte_size(text))
    escaped
  end

  defp spend(bytes) do
    case Process.get(@budget) do
      nil -> :ok
      left when left >= bytes -> Process.put(@budget, left - bytes)
      _left -> throw({@budget, :spent})
    end
  end
end
