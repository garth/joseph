defmodule JosephWeb.WidgetBars do
  @moduledoc """
  The geometry of a widget's bars node (`JosephWeb.WidgetComponents`): a
  bar for each item of a list, on one scale, with reference lines across
  them.

  Positions are percentages of the scale, so the HTML places them at any
  width. The scale runs from the lowest of 0, the values and the
  references up to `max` when the spec gives one, and otherwise up to the
  largest value or reference, but no further than twice the largest
  positive reference, so that one far-off bar does not flatten the rest.
  A bar past the top is drawn to the end and marked `clipped`. Every
  figure is held within 10^15 of 0 before it is placed or written, which
  is as far as an item's value may go.
  """

  @bound 1.0e15

  @doc """
  The bars and references for `items` (maps with `"label"`, `"value"` and
  optionally `"tone"` and `"note"`). `opts`: `:max` (a number or nil),
  `:refs` (`[%{value: number, label: text | nil}]`) and `:tone`, the tone
  of an item that has none.

  Returns `%{bars: [...], refs: [...], lo: number, hi: number}`. Each bar
  has `:label`, `:value`, `:tone`, `:note`, `:start` and `:size` (where
  its fill begins and how long it is, from 0 towards its value) and
  `:clipped`. Each reference has `:value`, `:label`, `:at`, `:align`
  (`start`, `centre` or `end`, for its label) and `:shown`, false when
  it falls outside a scale that `:max` fixed.
  """
  def build(items, opts \\ []) do
    items =
      for %{"label" => label, "value" => value} = item <- List.wrap(items),
          is_binary(label) and is_number(value) do
        %{
          label: label,
          value: bound(value),
          tone: item["tone"] || opts[:tone],
          note: if(is_binary(item["note"]), do: item["note"])
        }
      end

    refs =
      for %{value: value} = ref <- Keyword.get(opts, :refs, []),
          is_number(value),
          do: %{ref | value: bound(value)}

    {lo, hi} = scale(Enum.map(items, & &1.value), Enum.map(refs, & &1.value), opts[:max])
    at = fn v -> ((v - lo) / (hi - lo) * 100) |> min(100.0) |> max(0.0) end
    zero = at.(0)

    %{
      lo: lo,
      hi: hi,
      bars:
        Enum.map(items, fn item ->
          end_at = at.(item.value)

          Map.merge(item, %{
            start: round1(min(zero, end_at)),
            size: round1(abs(end_at - zero)),
            clipped: item.value > hi
          })
        end),
      refs:
        Enum.map(refs, fn ref ->
          position = at.(ref.value)

          Map.merge(ref, %{
            at: round1(position),
            align: align(position),
            shown: ref.value >= lo and ref.value <= hi
          })
        end)
    }
  end

  defp scale(values, refs, max) do
    lo = Enum.min([0 | values ++ refs])
    max = if is_number(max), do: bound(max)

    hi =
      if max && max > lo do
        max
      else
        top = Enum.max([0 | values ++ refs])
        cap = refs |> Enum.filter(&(&1 > 0)) |> Enum.max(fn -> nil end)
        if cap, do: min(top, 2 * cap), else: top
      end

    if hi > lo, do: {lo, hi}, else: {lo, lo + 1}
  end

  defp bound(v) when v > @bound, do: @bound
  defp bound(v) when v < -@bound, do: -@bound
  defp bound(v), do: v

  defp align(position) when position < 8, do: "start"
  defp align(position) when position > 92, do: "end"
  defp align(_position), do: "centre"

  defp round1(x), do: Float.round(x * 1.0, 1)
end
