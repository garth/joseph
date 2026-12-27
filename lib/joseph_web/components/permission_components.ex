defmodule JosephWeb.PermissionComponents do
  @moduledoc """
  What a permission request asks for, drawn from `JosephWeb.PermissionView`'s
  rows: each argument as a labelled row. The request's card
  (`JosephWeb.JosephComponents.permission/1`) and the task's log both use it,
  so the two show the same thing.

  Nothing is folded or cut: the card scrolls, and opens to the full screen
  (`assets/js/permission_card.js`). A command, a file or a patch is drawn a
  line at a time, each line with its number (the `.exact` rules in
  `app.css`), so that a line that wraps is not taken for two. Characters
  that a browser would not show, or that would mislead, are drawn as small
  labels (`JosephWeb.VisibleText`).
  """
  use Phoenix.Component

  import JosephWeb.CoreComponents, only: [icon: 1]
  import Phoenix.HTML, only: [raw: 1]

  alias JosephWeb.{PermissionView, VisibleText}

  # A line up to this long fits in one row on any screen, in bytes.
  @one_row 30

  # How many codes the notice explains.
  @codes 6

  @doc """
  The view of a request with its rows cut into pieces, which `input/1` and
  `notice/1` draw. Worked out once, since both need it.
  """
  def view(tool_name, tool_input, opts \\ []) do
    view = PermissionView.build(tool_name, tool_input, opts)
    {meta, rows} = Enum.split_with(view.rows, &match?({:meta, _, _}, &1))
    rows = Enum.map(rows, &visible/1)
    meta = for {:meta, label, value} <- meta, do: {words(label), words(value)}
    names = [words(view.tool), words(view.via || "")]

    everything =
      names ++
        Enum.map(meta, &Tuple.to_list/1) ++
        Enum.map(rows, fn {_kind, label, body} -> [label | bodies(body)] end)

    view
    |> Map.merge(%{rows: rows, meta: meta, tool: hd(names), via: view.via && Enum.at(names, 1)})
    |> Map.merge(everything |> List.flatten() |> marks())
  end

  # How many marks there are, and what each code among them means.
  defp marks(pieces) do
    codes = for {:mark, _character, code, name} <- pieces, uniq: true, do: {code, name}
    markers = for {:masked, marker} <- pieces, uniq: true, do: marker
    Map.merge(VisibleText.count([pieces]), %{codes: codes, markers: markers})
  end

  # A row's label and its text in pieces: lines for what is read as
  # written, `{op, line}` for a diff, and items of lines for a list.
  defp visible({:diff, label, lines}) do
    {:diff, words(label),
     Enum.map(lines, fn {op, text} -> {op, text |> VisibleText.lines() |> hd()} end)}
  end

  defp visible({:list, label, items}),
    do: {:list, words(label), Enum.map(items, &VisibleText.lines/1)}

  defp visible({kind, label, text}), do: {kind, words(label), VisibleText.lines(text)}

  defp bodies([{op, _line} | _] = lines) when op in [:eq, :del, :ins, :gap],
    do: Enum.map(lines, &elem(&1, 1))

  defp bodies(lines), do: lines

  # A name or a label, which is one line: a line break in it is marked too.
  defp words(text) do
    text
    |> VisibleText.lines()
    |> Enum.intersperse([{:mark, "\n", "LF", "line break, U+000A"}])
    |> Enum.concat()
  end

  attr :id, :string, required: true
  attr :request, :map, required: true, doc: "the payload's fields, with names as strings"

  @doc "A request as the task's log keeps it: all of it, with nothing to press."
  def record(assigns) do
    request = assigns.request

    assigns =
      assign(
        assigns,
        :view,
        view(request["tool_name"], request["tool_input"],
          screen?: request["screen"] == true,
          partial?: request["partial"] == true
        )
      )

    ~H"""
    <div class="space-y-1.5">
      <.notice id={@id} view={@view} />
      <.input id={@id} view={@view} />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :view, :map, required: true, doc: "from `view/3`"

  @doc "The rows of a request, small facts such as a timeout first."
  def input(assigns) do
    assigns = assign(assigns, :rows, Enum.with_index(assigns.view.rows))

    ~H"""
    <div id={"#{@id}-input"} class="min-w-0 space-y-2">
      <ul :if={@view.meta != []} id={"#{@id}-meta"} class="flex flex-wrap gap-1.5">
        <li
          :for={{label, value} <- @view.meta}
          class="max-w-full break-words rounded-xl bg-well px-2 py-0.5 text-xs text-ink-muted"
        >
          <.pieces line={label} />: <span class="text-ink"><.pieces line={value} /></span>
        </li>
      </ul>
      <dl :if={@rows != []} class="space-y-2">
        <div
          :for={{{kind, label, body}, n} <- @rows}
          id={"#{@id}-row-#{n}"}
          data-kind={kind}
          class="min-w-0"
        >
          <dt class="mb-0.5 text-xs font-medium text-ink-muted">
            <.pieces line={label} /><span
              :if={kind in [:code, :patch] and length(body) > 1}
              class="font-normal"
            > · {length(body)} lines</span>
          </dt>
          <dd class="min-w-0"><.value kind={kind} body={body} /></dd>
        </div>
      </dl>
      <p :if={@rows == [] and @view.meta == []} class="text-sm text-ink-muted">
        The agent gave no details.
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :view, :map, required: true
  attr :class, :string, default: nil

  @doc """
  What to know before reading a request: that it holds characters that
  would not have shown, that a value was masked, or that part of it is
  missing. Nothing when there is nothing to say.
  """
  def notice(assigns) do
    assigns =
      assign(
        assigns,
        :notes,
        [hidden_note(assigns.view), masked_note(assigns.view.markers) | assigns.view.notes]
        |> Enum.filter(& &1)
      )

    ~H"""
    <ul :if={@notes != []} id={"#{@id}-notice"} class={["space-y-1 text-xs text-ink", @class]}>
      <li :for={note <- @notes} class="flex gap-1.5">
        <.icon name="hero-exclamation-triangle-mini" class="size-4 shrink-0 text-warning" />
        <span class="min-w-0">{note}</span>
      </li>
    </ul>
    """
  end

  defp hidden_note(%{hidden: 0}), do: nil

  # A title shows what a code means under a mouse, and a phone has none,
  # so the codes are explained here too.
  defp hidden_note(%{hidden: n, codes: codes}) do
    marked =
      if n == 1,
        do: "One spot here is easy to miss or misread, so it is marked.",
        else: "#{n} spots here are easy to miss or misread, so they are marked."

    shown = Enum.take(codes, @codes)
    more = length(codes) - length(shown)

    key =
      Enum.map_join(shown, "; ", fn {code, name} ->
        "#{code} is #{name |> String.split(",") |> hd()}"
      end)

    cond do
      codes == [] -> marked
      more > 0 -> "#{marked} #{key}; and #{more} more."
      true -> "#{marked} #{key}."
    end
  end

  defp masked_note([]), do: nil

  # An agent can write the marker itself, so this doesn't say that a value
  # was taken out.
  defp masked_note(markers) do
    "#{Enum.map_join(markers, " and ", &"“#{&1}”")} marks where a secret may have been taken out. The panel can't show what was there."
  end

  attr :kind, :atom, required: true
  attr :body, :any, required: true

  defp value(%{kind: :diff} = assigns) do
    ~H"""
    <pre class={box_class()} data-exact="diff" phx-no-format><span
        :for={{op, line} <- @body}
        class={["exact-line", diff_class(op)]}
      ><span class="exact-sign">{diff_mark(op)}</span><.pieces line={line} /></span></pre>
    """
  end

  defp value(%{kind: kind} = assigns) when kind in [:code, :patch] do
    ~H"""
    <pre
      class={box_class()}
      data-exact={if length(@body) > 1, do: "numbered", else: "single"}
      style={"--exact-digits: #{@body |> length() |> Integer.digits() |> length()}"}
      phx-no-format
    ><span
        :for={line <- @body}
        class={["exact-line", @kind == :patch && patch_class(line)]}
      ><.pieces line={line} /></span></pre>
    """
  end

  defp value(%{kind: :path} = assigns) do
    ~H"""
    <code class="exact-inline break-all rounded-md bg-well px-1.5 py-0.5 text-xs"><.block lines={
      @body
    } /></code>
    """
  end

  # An address with anything in it that misleads is not a link: the page
  # it leads to would not be the one it seems to name.
  defp value(%{kind: :link, body: [[{:text, url}]]} = assigns) do
    assigns = assign(assigns, :url, url)

    ~H"""
    <a
      href={@url}
      target="_blank"
      rel="noopener noreferrer"
      class="exact-inline break-all text-sm text-primary underline underline-offset-2"
    >{@url}</a>
    """
  end

  defp value(%{kind: :link} = assigns) do
    ~H"""
    <span class="exact-inline break-all text-sm"><.block lines={@body} /></span>
    """
  end

  defp value(%{kind: :list} = assigns) do
    ~H"""
    <ul class="list-disc space-y-0.5 pl-5 text-sm marker:text-ink-muted">
      <li :for={item <- @body} class="whitespace-pre-wrap break-words" phx-no-format><span
          :if={item == [[]]}
          class="text-ink-muted"
        >empty</span><.block lines={item} /></li>
    </ul>
    """
  end

  defp value(%{kind: :text} = assigns) do
    ~H"""
    <p class="whitespace-pre-wrap break-words text-sm" phx-no-format><.block lines={@body} /></p>
    """
  end

  attr :lines, :list, required: true

  # Lines in running text. These two templates are on one line because
  # white space counts where they are drawn.
  defp block(assigns) do
    ~H"{@lines |> Enum.map(&html/1) |> Enum.intersperse(?\n) |> raw()}"
  end

  attr :line, :list, required: true

  @doc "One line in pieces, with what would not show, or would mislead, labelled."
  def pieces(assigns), do: ~H"{@line |> html() |> raw()}"

  # Written as a string and not as a template: a file can have thousands
  # of lines. Every value goes through `escape/1`.
  defp html(line) do
    if byte_size(VisibleText.source([line])) > @one_row,
      do: whole_words(line),
      else: Enum.map(line, &piece/1)
  end

  # A browser may end a row after a `/` or a `-`, and does not show a space
  # that falls at a row's end. `rm -rf /tmp` and `rm -rf / tmp` could then
  # look the same, so a word goes to the next row whole, with the marks in
  # it. Words of plain letters are never broken and stay as they are.
  defp whole_words(line) do
    line
    |> Enum.flat_map(&word_parts/1)
    |> Enum.chunk_by(&(elem(&1, 0) == :gap))
    |> Enum.map(fn parts ->
      html = Enum.map(parts, &elem(&1, 1))

      if match?([{:gap, _} | _], parts) or match?([{:plain, _}], parts),
        do: html,
        else: [~s(<span class="exact-word">), html, "</span>"]
    end)
  end

  defp word_parts({:text, text}) do
    ~r/[ \t]/
    |> Regex.split(text, include_captures: true, trim: true)
    |> Enum.map(fn
      " " -> {:gap, " "}
      "\t" -> {:gap, tab()}
      word -> {if(word =~ ~r/[^A-Za-z0-9_.,:;='"]/, do: :sign, else: :plain), escape(word)}
    end)
  end

  defp word_parts({:spaces, _text, _place} = piece), do: [{:gap, piece(piece)}]
  defp word_parts(piece), do: [{:sign, piece(piece)}]

  defp piece({:text, text}) do
    text |> String.split("\t") |> Enum.map(&escape/1) |> Enum.intersperse(tab())
  end

  defp piece({:spaces, text, place}) do
    words = spaces_in_words(text, place)

    drawn =
      text
      |> String.split("\t")
      |> Enum.map(&String.duplicate("·", String.length(&1)))
      |> Enum.intersperse(tab())

    labelled("exact-spaces", words, drawn)
  end

  defp piece({:mark, _character, code, name}), do: labelled("exact-mark", name, escape(code))

  defp piece({:lookalike, letter, script}) do
    [
      ~s(<span class="exact-lookalike" title="#{script} letter">),
      escape(letter),
      ~s(<span class="sr-only"> [#{script} letter] </span></span>)
    ]
  end

  defp piece({:masked, marker}) do
    [
      ~s(<span class="exact-masked" title="A secret may have been taken out here">),
      escape(marker),
      "</span>"
    ]
  end

  # What is drawn is for the eye; a screen reader gets the words.
  defp labelled(class, words, drawn) do
    [
      ~s(<span class="#{class}" title="#{words}"><span aria-hidden="true">),
      drawn,
      ~s(</span><span class="sr-only"> [#{words}] </span></span>)
    ]
  end

  # The tab itself is on the page, so columns line up as they should; the
  # style sheet draws an arrow over it.
  defp tab, do: ~s(<span class="exact-tab">\t</span>)

  defp spaces_in_words(text, place) do
    tabs = text |> String.graphemes() |> Enum.count(&(&1 == "\t"))

    counts =
      [{String.length(text) - tabs, "space"}, {tabs, "tab"}]
      |> Enum.reject(fn {n, _noun} -> n == 0 end)
      |> Enum.map_join(" and ", fn {n, noun} -> Joseph.Tasks.count(n, noun) end)

    if place == :trailing, do: counts <> " at the end of the line", else: counts
  end

  defp escape(text) do
    {:safe, safe} = Phoenix.HTML.html_escape(text)
    safe
  end

  defp box_class do
    "exact rounded-xl bg-well py-2 font-mono text-xs inset-shadow-xs"
  end

  defp diff_class(:ins), do: "bg-success/15"
  defp diff_class(:del), do: "bg-error/15"
  defp diff_class(:gap), do: "text-ink-muted italic"
  defp diff_class(:eq), do: "text-ink-muted"

  defp diff_mark(:ins), do: "+"
  defp diff_mark(:del), do: "-"
  defp diff_mark(:eq), do: " "
  defp diff_mark(:gap), do: ""

  defp patch_class([{:text, "+" <> _} | _]), do: "bg-success/15"
  defp patch_class([{:text, "-" <> _} | _]), do: "bg-error/15"
  defp patch_class([{:text, "***" <> _} | _]), do: "font-semibold"
  defp patch_class([{:text, "@@" <> _} | _]), do: "text-ink-muted"
  defp patch_class(_line), do: ""
end
