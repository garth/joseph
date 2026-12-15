defmodule JosephWeb.PermissionComponents do
  @moduledoc """
  What a permission request asks for, drawn from `JosephWeb.PermissionView`'s
  rows: the tool's name, then each argument as a labelled row. Long text is
  folded behind a summary line, so a request stays short on a phone and the
  whole of it is one tap away.
  """
  use Phoenix.Component

  alias JosephWeb.PermissionView

  # Text longer than this many characters or lines is folded.
  @fold_chars 360
  @fold_lines 8

  attr :id, :string, required: true
  attr :tool_name, :any, default: nil
  attr :tool_input, :any, default: nil

  @doc "The rows of a request, in a block with the tool's name above them."
  def input(assigns) do
    view = PermissionView.build(assigns.tool_name, assigns.tool_input)
    {meta, rows} = Enum.split_with(view.rows, &match?({:meta, _, _}, &1))
    assigns = assign(assigns, view: view, rows: Enum.with_index(rows), meta: meta)

    ~H"""
    <div id={"#{@id}-input"} class="min-w-0 space-y-2">
      <dl :if={@rows != []} class="space-y-2">
        <div
          :for={{row, n} <- @rows}
          id={"#{@id}-row-#{n}"}
          data-kind={elem(row, 0)}
          class="min-w-0"
        >
          <dt class="mb-0.5 text-xs font-medium text-ink-muted">{elem(row, 1)}</dt>
          <dd class="min-w-0"><.value row={row} id={"#{@id}-row-#{n}"} /></dd>
        </div>
      </dl>
      <ul :if={@meta != []} id={"#{@id}-meta"} class="flex flex-wrap gap-1.5">
        <li
          :for={{:meta, label, value} <- @meta}
          class="rounded-full bg-well px-2 py-0.5 text-xs text-ink-muted"
        >
          {label}: <span class="text-ink">{value}</span>
        </li>
      </ul>
    </div>
    """
  end

  attr :row, :any, required: true
  attr :id, :string, required: true

  defp value(%{row: {:diff, _label, lines}} = assigns) do
    assigns = assign(assigns, :lines, lines)

    ~H"""
    <pre class={box_class()}><span
        :for={{op, text} <- @lines}
        class={["block", diff_class(op)]}
      >{diff_mark(op)}{text}</span></pre>
    """
  end

  defp value(%{row: {:patch, _label, text}} = assigns) do
    assigns = assign(assigns, :lines, String.split(text, "\n"))

    ~H"""
    <.fold text={elem(@row, 2)} id={@id}>
      <pre class={box_class()}><span
          :for={line <- @lines}
          class={["block", patch_class(line)]}
        >{line}</span></pre>
    </.fold>
    """
  end

  defp value(%{row: {:code, _label, text}} = assigns) do
    assigns = assign(assigns, :text, text)

    ~H"""
    <.fold text={@text} id={@id}>
      <pre class={box_class()}>{@text}</pre>
    </.fold>
    """
  end

  defp value(%{row: {:path, _label, path}} = assigns) do
    assigns = assign(assigns, :path, path)

    ~H"""
    <code class="break-all rounded-md bg-well px-1.5 py-0.5 text-xs">{@path}</code>
    """
  end

  defp value(%{row: {:link, _label, url}} = assigns) do
    assigns = assign(assigns, :url, url)

    ~H"""
    <a
      href={@url}
      target="_blank"
      rel="noopener noreferrer"
      class="break-all text-sm text-primary underline underline-offset-2"
    >{@url}</a>
    """
  end

  defp value(%{row: {:list, _label, items}} = assigns) do
    assigns = assign(assigns, :items, items)

    ~H"""
    <ul class="space-y-0.5 text-sm">
      <li :for={item <- @items} class="break-words">{item}</li>
    </ul>
    """
  end

  defp value(%{row: {:text, _label, text}} = assigns) do
    assigns = assign(assigns, :text, text)

    ~H"""
    <.fold text={@text} id={@id}>
      <p class="whitespace-pre-wrap break-words text-sm">{@text}</p>
    </.fold>
    """
  end

  attr :text, :string, required: true
  attr :id, :string, required: true
  slot :inner_block, required: true

  # Short text is shown whole. Long text shows its first line and opens on
  # a tap.
  defp fold(assigns) do
    lines = String.split(assigns.text, "\n")

    assigns =
      assign(assigns,
        long?: String.length(assigns.text) > @fold_chars or length(lines) > @fold_lines,
        first: lines |> hd() |> String.slice(0, 120),
        count: length(lines)
      )

    ~H"""
    <details :if={@long?} id={"#{@id}-fold"} class="group">
      <summary class="cursor-pointer list-none text-sm marker:hidden">
        <span class="block truncate rounded-xl bg-well px-2.5 py-1.5 font-mono text-xs group-open:hidden">
          {@first}
        </span>
        <span class="mt-1 block text-xs text-ink-muted group-open:hidden">
          Show all {@count} {if @count == 1, do: "line", else: "lines"}
        </span>
        <span class="hidden text-xs text-ink-muted group-open:block">Hide</span>
      </summary>
      <div class="mt-1">{render_slot(@inner_block)}</div>
    </details>
    <div :if={!@long?}>{render_slot(@inner_block)}</div>
    """
  end

  defp box_class do
    "max-h-48 overflow-auto rounded-xl bg-well p-2.5 font-mono text-xs leading-relaxed " <>
      "whitespace-pre-wrap break-words inset-shadow-xs"
  end

  defp diff_class(:ins), do: "bg-success/15"
  defp diff_class(:del), do: "bg-error/15"
  defp diff_class(:gap), do: "text-ink-muted italic"
  defp diff_class(:eq), do: "text-ink-muted"

  defp diff_mark(:ins), do: "+ "
  defp diff_mark(:del), do: "- "
  defp diff_mark(:eq), do: "  "
  defp diff_mark(:gap), do: ""

  defp patch_class("+" <> _), do: "bg-success/15"
  defp patch_class("-" <> _), do: "bg-error/15"
  defp patch_class("***" <> _), do: "font-semibold"
  defp patch_class("@@" <> _), do: "text-ink-muted"
  defp patch_class(_line), do: ""
end
