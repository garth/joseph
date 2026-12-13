defmodule Joseph.Widgets.Layout do
  @moduledoc """
  The user's arrangement of the widgets: `layout.json` in the vault's
  `widgets/` folder. It holds the order of the widgets, and for each one
  the width the user chose (`half` or `full`, or none, which leaves the
  size the spec suggests) and whether it is hidden:

      {
        "widgets": [
          {"id": "fitness", "width": "full"},
          {"id": "calories-today"},
          {"id": "ci-joseph", "hidden": true}
        ],
        "updated_at": "2026-12-13T10:00:00Z",
        "updated_by": "user"
      }

  The functions here are pure; `Joseph.Widgets` reads and writes the file
  under the widgets folder's lock. A widget the layout does not name comes
  after those it names, oldest first, so a new widget goes to the end. An
  entry for a widget that has been deleted stays, so that a restored
  widget comes back where it was; `prune/2` drops the entries of widgets
  that are gone for good.

  Arranging changes no widget's spec or `version`.
  """

  alias Joseph.Widgets.{Spec, Widget}

  defstruct entries: [], updated_at: nil, updated_by: nil

  @widths ~w(half full)

  @doc "The widths a user can choose."
  def widths, do: @widths

  @doc """
  Reads the text of `layout.json`. Entries that are not objects with a
  widget id, and repeated ids, are left out; a width or hidden that is not
  one of the allowed values reads as none. Returns `{:ok, layout}`, or
  `{:error, message}` for text that is not a JSON object.
  """
  def parse(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = map} ->
        entries =
          case map["widgets"] do
            list when is_list(list) -> list
            _ -> []
          end
          |> Enum.flat_map(&entry/1)
          |> Enum.uniq_by(& &1.id)

        {:ok,
         %__MODULE__{
           entries: entries,
           updated_at: instant(map["updated_at"]),
           updated_by: if(is_binary(map["updated_by"]), do: map["updated_by"])
         }}

      {:ok, _other} ->
        {:error, "layout.json is not a JSON object"}

      {:error, _} ->
        {:error, "layout.json is not JSON"}
    end
  end

  defp entry(%{"id" => id} = item) when is_binary(id) do
    if Spec.id?(id) do
      [
        %{
          id: id,
          width: if(item["width"] in @widths, do: item["width"]),
          hidden: item["hidden"] == true
        }
      ]
    else
      []
    end
  end

  defp entry(_item), do: []

  defp instant(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  defp instant(_), do: nil

  @doc "The text of `layout.json` for a layout."
  def encode(%__MODULE__{} = layout) do
    widgets =
      Enum.map(layout.entries, fn entry ->
        Jason.OrderedObject.new(
          [{"id", entry.id}] ++
            if(entry.width, do: [{"width", entry.width}], else: []) ++
            if(entry.hidden, do: [{"hidden", true}], else: [])
        )
      end)

    Jason.OrderedObject.new([
      {"widgets", widgets},
      {"updated_at", layout.updated_at && DateTime.to_iso8601(layout.updated_at)},
      {"updated_by", layout.updated_by}
    ])
    |> Jason.encode!(pretty: true)
    |> Kernel.<>("\n")
  end

  @doc """
  Puts `widgets`, given oldest first, in the layout's order, with the
  user's width and hidden on each.
  """
  def place(%__MODULE__{} = layout, widgets) do
    by_id = Map.new(widgets, &{&1.id, &1})

    named =
      for entry <- layout.entries, %Widget{} = widget <- [by_id[entry.id]] do
        %{widget | width: entry.width, hidden: entry.hidden}
      end

    named_ids = MapSet.new(named, & &1.id)
    named ++ Enum.reject(widgets, &MapSet.member?(named_ids, &1.id))
  end

  @doc """
  Applies one change, given the ids of the widgets there are, oldest
  first. Returns `{:ok, layout}` or `{:error, reason}`.

  - `{:move, id, :up | :down}` moves a shown widget past the shown widget
    before or after it. At either end it stays where it is.
  - `{:move_to, id, index}` puts a shown widget at `index` among the shown
    widgets, counted from 0.
  - `{:order, ids}` puts the widgets named first, in that order, and the
    rest after them in the order they had.
  - `{:set, id, changes}` sets `:width` (`"half"`, `"full"` or `nil`, the
    spec's size) and `:hidden`, each only when given.
  """
  def arrange(%__MODULE__{} = layout, live, op) do
    entries = complete(layout.entries, live)
    live_set = MapSet.new(live)

    with {:ok, entries} <- change(entries, live_set, op) do
      {:ok, %{layout | entries: entries}}
    end
  end

  # Every widget there is gets an entry, the new ones at the end.
  defp complete(entries, live) do
    known = MapSet.new(entries, & &1.id)

    entries ++
      for id <- live, not MapSet.member?(known, id), do: %{id: id, width: nil, hidden: false}
  end

  defp change(entries, live, {:move, id, direction}) when direction in [:up, :down] do
    with :ok <- check_live(id, live),
         :ok <- check_shown(entries, id) do
      shown = shown_ids(entries, live)
      at = Enum.find_index(shown, &(&1 == id))

      case direction do
        :up when at > 0 ->
          {:ok, insert_before(entries, id, Enum.at(shown, at - 1))}

        :down when at < length(shown) - 1 ->
          {:ok, insert_after(entries, id, Enum.at(shown, at + 1))}

        _ ->
          {:ok, entries}
      end
    end
  end

  defp change(entries, live, {:move_to, id, index}) when is_integer(index) do
    with :ok <- check_live(id, live),
         :ok <- check_shown(entries, id) do
      others = entries |> shown_ids(live) |> List.delete(id)

      cond do
        others == [] -> {:ok, entries}
        index <= 0 -> {:ok, insert_before(entries, id, hd(others))}
        index >= length(others) -> {:ok, insert_after(entries, id, List.last(others))}
        true -> {:ok, insert_before(entries, id, Enum.at(others, index))}
      end
    end
  end

  defp change(entries, live, {:order, ids}) when is_list(ids) do
    cond do
      not Enum.all?(ids, &is_binary/1) ->
        {:error, {:invalid_layout, "order is a list of widget ids"}}

      length(Enum.uniq(ids)) != length(ids) ->
        {:error, {:invalid_layout, "order names a widget more than once"}}

      missing = Enum.find(ids, &(not MapSet.member?(live, &1))) ->
        {:error, {:not_found, missing}}

      true ->
        by_id = Map.new(entries, &{&1.id, &1})
        first = Enum.map(ids, &by_id[&1])
        {:ok, first ++ Enum.reject(entries, &(&1.id in ids))}
    end
  end

  defp change(entries, live, {:set, id, changes}) when is_map(changes) do
    with :ok <- check_live(id, live),
         :ok <- check_width(changes),
         :ok <- check_hidden(changes) do
      {:ok,
       Enum.map(entries, fn
         %{id: ^id} = entry ->
           entry
           |> then(&if(Map.has_key?(changes, :width), do: %{&1 | width: changes.width}, else: &1))
           |> then(
             &if(Map.has_key?(changes, :hidden), do: %{&1 | hidden: changes.hidden}, else: &1)
           )

         entry ->
           entry
       end)}
    end
  end

  defp change(_entries, _live, op),
    do: {:error, {:invalid_layout, "unknown change #{inspect(op)}"}}

  defp check_live(id, live) do
    if MapSet.member?(live, id), do: :ok, else: {:error, {:not_found, id}}
  end

  defp check_shown(entries, id) do
    if Enum.find(entries, &(&1.id == id)).hidden,
      do: {:error, {:hidden, id}},
      else: :ok
  end

  defp check_width(%{width: width}) when width not in [nil | @widths],
    do: {:error, {:invalid_layout, "width is half, full or null"}}

  defp check_width(_changes), do: :ok

  defp check_hidden(%{hidden: hidden}) when not is_boolean(hidden),
    do: {:error, {:invalid_layout, "hidden is true or false"}}

  defp check_hidden(_changes), do: :ok

  defp shown_ids(entries, live) do
    for %{id: id, hidden: false} <- entries, MapSet.member?(live, id), do: id
  end

  defp insert_before(entries, id, target) do
    moved = Enum.find(entries, &(&1.id == id))
    rest = Enum.reject(entries, &(&1.id == id))
    at = Enum.find_index(rest, &(&1.id == target))
    List.insert_at(rest, at, moved)
  end

  defp insert_after(entries, id, target) do
    moved = Enum.find(entries, &(&1.id == id))
    rest = Enum.reject(entries, &(&1.id == id))
    at = Enum.find_index(rest, &(&1.id == target))
    List.insert_at(rest, at + 1, moved)
  end

  @doc """
  Drops the entries for which `keep?` is false: `Joseph.Widgets` keeps
  those of widgets there are and of widgets with a deleted copy.
  """
  def prune(%__MODULE__{} = layout, keep?),
    do: %{layout | entries: Enum.filter(layout.entries, &keep?.(&1.id))}

  @doc "The entry for `id`, or nil."
  def entry_for(%__MODULE__{entries: entries}, id), do: Enum.find(entries, &(&1.id == id))
end
