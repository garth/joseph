defmodule Joseph.Widgets do
  @moduledoc """
  Widgets: small cards that Joseph builds and keeps up to date, which the
  web app shows in an overlay (`JosephWeb.WidgetsComponent`). GitHub issue
  #104 has the design and `docs/widgets-plan.md` the phases.

  A widget is data, never code. Its spec (`Joseph.Widgets.Spec`) is JSON
  checked against a fixed table of node types, and the web app draws it
  with its own components. The spec and the data are kept apart, so a
  change to one never touches the other.

  Widgets live in the vault's `widgets/` folder, one folder each
  (`Joseph.Widgets.Widget` has the files), with an index, `WIDGETS.md`,
  that the server keeps and Joseph is given at launch. Every write goes
  through `Joseph.Vault` under the folder's lock, so it is atomic and one
  at a time. A deleted widget moves to `.deleted/<id>-<time>/`, from
  where `restore/2` brings back the latest. Nothing is ever pruned.

  The folder is read when asked; nothing polls it yet. A widget whose
  files fail the checks is listed with its problems and no spec.

  Limits are under `config :joseph, :widgets` (`limits/0`), and a write
  over one is refused, never trimmed. So is a write holding anything that
  `Joseph.Transcript.redact/1` would change.

  Each change is broadcast on the `widgets` topic as `{:widget_changed,
  id}`. The server also keeps when a widget last changed and when the
  user last opened the overlay (`marks/0`), as preferences, so that the
  header's button can show changes not yet seen on every device; those go
  out as `{:widget_marks, marks}`.
  """

  import Ecto.Query, only: [from: 2]

  alias Joseph.Preferences.Preference
  alias Joseph.Repo
  alias Joseph.Vault
  alias Joseph.Widgets.{Spec, Widget}

  @topic "widgets"
  @index "WIDGETS.md"
  @deleted ".deleted"

  @defaults [
    max_widgets: 100,
    max_spec_bytes: 32 * 1024,
    max_data_bytes: 64 * 1024,
    max_notes_bytes: 8 * 1024,
    max_nodes: 60,
    max_depth: 6
  ]

  @doc "The limits in force: `config :joseph, :widgets` over the defaults."
  def limits, do: Keyword.merge(@defaults, Application.get_env(:joseph, :widgets, []))

  defp limit(key), do: Keyword.fetch!(limits(), key)

  def topic, do: @topic
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  @doc "Where the widgets are."
  def dir, do: Vault.location(:widgets)

  # Reading ----------------------------------------------------------------

  @doc """
  Every widget, in the order they were made. A widget whose files cannot
  be read has `spec: nil` and its `problems`.
  """
  def list do
    case File.ls(dir()) do
      {:ok, names} ->
        names
        |> Enum.filter(&Spec.id?/1)
        |> Enum.map(&read/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(&{&1.created && DateTime.to_unix(&1.created), &1.id})

      {:error, _reason} ->
        []
    end
  end

  @doc "The widget `id`: `{:ok, widget}` or `{:error, :not_found}`."
  def get(id) do
    case Spec.id?(id) && read(id) do
      %Widget{} = widget -> {:ok, widget}
      _ -> {:error, :not_found}
    end
  end

  defp read(id) do
    with {:ok, folder} <- Vault.resolve(:widgets, id),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(folder) do
      case read_text(Path.join(folder, "widget.md"), limit(:max_spec_bytes)) do
        {:ok, text} ->
          case Widget.parse(id, text, limits()) do
            {:ok, widget} ->
              data =
                case read_text(Path.join(folder, "data.json"), limit(:max_data_bytes)) do
                  {:ok, data} -> data
                  {:error, _} -> nil
                end

              Widget.put_data(widget, data)

            {:error, problems} ->
              %Widget{id: id, problems: problems}
          end

        {:error, :enoent} ->
          nil

        {:error, reason} ->
          %Widget{id: id, problems: [%{path: "widget.md", message: reason}]}
      end
    else
      _ -> nil
    end
  end

  # A link is refused, as everywhere in the vault.
  defp read_text(path, max) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > max ->
        {:error, "the file is #{size} bytes, over the limit of #{max}"}

      {:ok, %File.Stat{type: :regular}} ->
        case File.read(path) do
          {:ok, text} ->
            if String.valid?(text), do: {:ok, text}, else: {:error, "the file is not UTF-8 text"}

          {:error, :enoent} ->
            {:error, :enoent}

          {:error, reason} ->
            {:error, "the file cannot be read: #{:file.format_error(reason)}"}
        end

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, "the file is a link, and links are not followed"}

      {:ok, _other} ->
        {:error, "it is not a file"}

      {:error, :enoent} ->
        {:error, :enoent}

      {:error, reason} ->
        {:error, "the file cannot be read: #{:file.format_error(reason)}"}
    end
  end

  # Writing ----------------------------------------------------------------

  @doc """
  Makes a widget. `opts`: `:notes`, `:by` (who asked, kept as
  `requested_by`) and `:now`. Returns `{:ok, widget}` or an error:
  `{:invalid_id, id}`, `{:exists, id}`, `{:invalid_spec, problems}`,
  `{:limit, text}` or `:secret`.
  """
  def create(id, spec, opts \\ []) do
    now = now(opts)

    with :ok <- check_id(id),
         {:ok, spec} <- check_spec(spec),
         :ok <- check_notes(opts[:notes]),
         :ok <- check_secret(spec, opts[:notes]) do
      locked(fn ->
        cond do
          File.exists?(Path.join(dir(), id)) ->
            {:error, {:exists, id}}

          count() >= limit(:max_widgets) ->
            {:error, {:limit, "there are #{count()} widgets of #{limit(:max_widgets)} allowed"}}

          true ->
            widget = %Widget{
              id: id,
              spec: spec,
              notes: opts[:notes] || "",
              version: 1,
              created: now,
              modified: now,
              requested_by: opts[:by]
            }

            with {:ok, widget} <- write_spec(widget),
                 {:ok, widget} <- write_data(widget) do
              changed(widget, now)
            end
        end
      end)
    end
  end

  @doc """
  Replaces a widget's spec, and its notes when `:notes` is given. With
  `:version`, the widget must still be at that version, or the answer is
  `{:conflict, version}`. A spec that drops a value the widget holds, or
  changes its type, is refused (`{:drops_data, names}`) unless
  `drop_data: true`, which then removes those values.
  """
  def update(id, spec, opts \\ []) do
    now = now(opts)

    with {:ok, spec} <- check_spec(spec),
         :ok <- check_notes(opts[:notes]),
         :ok <- check_secret(spec, opts[:notes]) do
      locked(fn ->
        with {:ok, widget} <- get_good(id),
             :ok <- check_version(widget, opts[:version]),
             {:ok, values} <- keep_values(widget, spec, opts[:drop_data] == true) do
          widget = %{
            widget
            | spec: spec,
              notes: opts[:notes] || widget.notes,
              version: widget.version + 1,
              modified: now,
              requested_by: opts[:by] || widget.requested_by
          }

          dropped? = values != widget.values

          with {:ok, widget} <- write_spec(widget),
               {:ok, widget} <-
                 if(dropped?, do: write_data(%{widget | values: values}), else: {:ok, widget}) do
            changed(widget, now)
          end
        end
      end)
    end
  end

  @doc """
  Sets values: each one given replaces the one held, `nil` removes it, and
  the rest stay. `:error` is a short message shown on the card; any write
  without one clears it. `opts`: `:by` and `:now`.
  """
  def set_data(id, values, opts \\ []) do
    now = now(opts)
    error = opts[:error]

    with :ok <- check_error(error) do
      locked(fn ->
        with {:ok, widget} <- get_good(id),
             {:ok, values} <- check_values(values, widget),
             :ok <- check_secret(Map.values(values) ++ [error]) do
          merged =
            widget.values
            |> Map.merge(values)
            |> Map.reject(fn {_name, value} -> is_nil(value) end)

          widget = %{
            widget
            | values: merged,
              updated_at: now,
              updated_by: opts[:by],
              error: error
          }

          with {:ok, widget} <- write_data(widget) do
            changed(widget, now)
          end
        end
      end)
    end
  end

  @doc """
  Moves a widget to `.deleted/<id>-<time>/`. Returns `{:ok, where}`, the
  folder's path in the widgets folder.
  """
  def delete(id, opts \\ []) do
    stamp = now(opts) |> Calendar.strftime("%Y%m%dT%H%M%SZ")

    locked(fn ->
      with :ok <- check_id(id),
           {:ok, from} <- Vault.resolve(:widgets, id),
           {:ok, %File.Stat{type: :directory}} <- File.lstat(from),
           where = unique(Path.join(@deleted, "#{id}-#{stamp}")),
           {:ok, to} <- Vault.resolve(:widgets, where),
           :ok <- File.mkdir_p(Path.dirname(to)),
           :ok <- File.rename(from, to) do
        write_index()
        broadcast({:widget_changed, id})
        {:ok, where}
      else
        {:error, {:invalid_id, _}} = error ->
          error

        {:error, reason} when is_atom(reason) and reason not in [:enoent, :invalid_path] ->
          {:error, {:file, id, reason}}

        _ ->
          {:error, :not_found}
      end
    end)
  end

  defp unique(where) do
    if File.exists?(Path.join(dir(), where)),
      do: unique(where <> "-" <> Integer.to_string(System.unique_integer([:positive]))),
      else: where
  end

  @doc """
  Brings back the latest deleted copy of `id`, as a new version. Refused
  with `{:exists, id}` while a widget of that id exists.
  """
  def restore(id, opts \\ []) do
    now = now(opts)

    with :ok <- check_id(id) do
      locked(fn ->
        cond do
          File.exists?(Path.join(dir(), id)) ->
            {:error, {:exists, id}}

          count() >= limit(:max_widgets) ->
            {:error, {:limit, "there are #{count()} widgets of #{limit(:max_widgets)} allowed"}}

          where = latest_deleted(id) ->
            with {:ok, from} <- Vault.resolve(:widgets, where),
                 {:ok, to} <- Vault.resolve(:widgets, id),
                 :ok <- File.rename(from, to) do
              case get_good(id) do
                {:ok, widget} ->
                  widget = %{widget | version: widget.version + 1, modified: now}
                  with {:ok, widget} <- write_spec(widget), do: changed(widget, now)

                # A copy whose files no longer pass is back all the same,
                # and shows with its problems.
                {:error, _} ->
                  write_index()
                  broadcast({:widget_changed, id})
                  get(id)
              end
            end

          true ->
            {:error, :not_found}
        end
      end)
    end
  end

  defp latest_deleted(id) do
    case File.ls(Path.join(dir(), @deleted)) do
      {:ok, names} ->
        names
        |> Enum.filter(&Regex.match?(~r/\A#{Regex.escape(id)}-\d{8}T\d{6}Z(-\d+)?\z/, &1))
        |> Enum.max_by(&deleted_order/1, fn -> nil end)
        |> case do
          nil -> nil
          name -> Path.join(@deleted, name)
        end

      _ ->
        nil
    end
  end

  defp deleted_order(name) do
    case Regex.run(~r/-(\d{8}T\d{6}Z)(?:-(\d+))?\z/, name) do
      [_, stamp] -> {stamp, 0}
      [_, stamp, n] -> {stamp, String.to_integer(n)}
    end
  end

  defp locked(fun), do: Vault.locked(:widgets, fun)

  defp get_good(id) do
    case get(id) do
      {:ok, %Widget{spec: nil, problems: problems}} -> {:error, {:broken, id, problems}}
      other -> other
    end
  end

  defp count do
    case File.ls(dir()) do
      {:ok, names} -> Enum.count(names, &Spec.id?/1)
      _ -> 0
    end
  end

  defp write_spec(%Widget{} = widget) do
    text = Widget.to_file(widget)
    max = limit(:max_spec_bytes)

    cond do
      byte_size(text) > max ->
        {:error,
         {:limit, "widget.md of #{widget.id} would be #{byte_size(text)} bytes of #{max} allowed"}}

      true ->
        with {:ok, _path} <- Vault.write(:widgets, widget.id <> "/widget.md", text) do
          write_index()
          {:ok, widget}
        end
    end
  end

  defp write_data(%Widget{} = widget) do
    text = Widget.data_file(widget)
    max = limit(:max_data_bytes)

    if byte_size(text) > max do
      {:error,
       {:limit, "data.json of #{widget.id} would be #{byte_size(text)} bytes of #{max} allowed"}}
    else
      with {:ok, _path} <- Vault.write(:widgets, widget.id <> "/data.json", text),
           do: {:ok, widget}
    end
  end

  defp changed(widget, now) do
    put_mark("widgets.changed_at", now)
    broadcast({:widget_changed, widget.id})
    broadcast({:widget_marks, marks()})
    {:ok, widget}
  end

  defp check_id(id) do
    if Spec.id?(id), do: :ok, else: {:error, {:invalid_id, id}}
  end

  defp check_spec(spec) do
    case Spec.validate(spec, limits()) do
      {:ok, spec} -> {:ok, spec}
      {:error, problems} -> {:error, {:invalid_spec, problems}}
    end
  end

  defp check_notes(nil), do: :ok

  defp check_notes(notes) do
    max = limit(:max_notes_bytes)

    if byte_size(notes) <= max,
      do: :ok,
      else: {:error, {:limit, "the notes are #{byte_size(notes)} bytes of #{max} allowed"}}
  end

  defp check_values(values, widget) do
    case Spec.validate_values(values, widget.spec["data"]["values"]) do
      {:ok, values} -> {:ok, values}
      {:error, problems} -> {:error, {:invalid_data, problems}}
    end
  end

  defp check_error(nil), do: :ok

  defp check_error(error) when is_binary(error) do
    if String.length(error) <= 200,
      do: :ok,
      else:
        {:error,
         {:invalid_data, [%{path: "/error", message: "at most 200 characters are allowed"}]}}
  end

  defp check_error(_error),
    do: {:error, {:invalid_data, [%{path: "/error", message: "expected text or null"}]}}

  defp check_version(_widget, nil), do: :ok
  defp check_version(%Widget{version: version}, version), do: :ok
  defp check_version(%Widget{version: version}, _given), do: {:error, {:conflict, version}}

  # The values a new spec still declares with the same type. Losing any
  # other needs drop_data.
  defp keep_values(widget, spec, drop?) do
    declared = spec["data"]["values"]

    {kept, lost} =
      Enum.split_with(widget.values, fn {name, _value} ->
        declared[name] == widget.spec["data"]["values"][name]
      end)

    cond do
      lost == [] or drop? -> {:ok, Map.new(kept)}
      true -> {:error, {:drops_data, lost |> Enum.map(&elem(&1, 0)) |> Enum.sort()}}
    end
  end

  # The spec's text and the notes, checked for anything that looks like a
  # secret. Each string is checked alone, so that JSON's quoting does not
  # hide one.
  defp check_secret(spec, notes), do: check_secret([notes | strings(spec)])

  defp check_secret(strings) do
    if Enum.any?(strings, &(is_binary(&1) and Joseph.Transcript.redact(&1) != &1)),
      do: {:error, :secret},
      else: :ok
  end

  defp strings(value) when is_binary(value), do: [value]
  defp strings(%{} = map), do: Enum.flat_map(map, fn {k, v} -> [k | strings(v)] end)
  defp strings(list) when is_list(list), do: Enum.flat_map(list, &strings/1)
  defp strings(_value), do: []

  defp now(opts), do: (opts[:now] || DateTime.utc_now()) |> DateTime.truncate(:second)

  defp broadcast(message), do: Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, message)

  # The index ----------------------------------------------------------------

  # WIDGETS.md: one line for each widget, which Joseph is given at launch.
  # It is written again whole after each change to the set or a layout.
  defp write_index do
    lines =
      for %Widget{spec: spec} = widget <- list(), spec != nil do
        about = if spec["description"], do: ": " <> spec["description"], else: ""
        "- [#{spec["title"]}](#{widget.id}/widget.md)#{about}"
      end

    text =
      "# Widgets\n\nOne line for each widget, kept by the server.\n\n" <>
        Enum.join(lines, "\n") <> if(lines == [], do: "", else: "\n")

    Vault.write(:widgets, @index, text)
  end

  @doc """
  The index for Joseph's instructions: at most 200 lines or 25 KB, or ""
  when there are no widgets.
  """
  def index_for_prompt do
    with {:ok, path} <- Vault.resolve(:widgets, @index),
         {:ok, text} <- read_text(path, 64 * 1024),
         lines = text |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, "- ")),
         [_ | _] <- lines do
      kept = Enum.take(lines, 200) |> Enum.join("\n") |> binary_part_safe(25 * 1024)

      if length(lines) > 200 or byte_size(kept) < byte_size(Enum.join(lines, "\n")),
        do: kept <> "\n(The index was cut here. Call list_widgets for the rest.)",
        else: kept
    else
      _ -> ""
    end
  end

  defp binary_part_safe(text, max) when byte_size(text) <= max, do: text

  defp binary_part_safe(text, max),
    do: text |> binary_part(0, max) |> String.replace_invalid("")

  # The marks for the header ---------------------------------------------------

  @doc """
  When a widget last changed (made, its layout changed, its data set, or
  restored) and when the user last looked at the widgets, as
  `%{changed_at: at, seen_at: at}`, either of which may be `nil`.
  """
  def marks do
    stored =
      Repo.all(
        from p in Preference,
          where: p.key in ["widgets.changed_at", "widgets.seen_at"],
          select: {p.key, p.value}
      )
      |> Map.new()

    %{
      changed_at: parse_mark(stored["widgets.changed_at"]),
      seen_at: parse_mark(stored["widgets.seen_at"])
    }
  end

  @doc "Whether there are changes the user has not seen."
  def unseen?(%{changed_at: nil}), do: false
  def unseen?(%{changed_at: _changed, seen_at: nil}), do: true
  def unseen?(%{changed_at: changed, seen_at: seen}), do: DateTime.compare(changed, seen) == :gt

  @doc """
  Records that the user has looked at the widgets now, and tells every
  page. Returns the marks.
  """
  def mark_seen(now \\ DateTime.utc_now()) do
    put_mark("widgets.seen_at", DateTime.truncate(now, :second))
    marks = marks()
    broadcast({:widget_marks, marks})
    marks
  end

  defp put_mark(key, at) do
    Repo.insert!(%Preference{key: key, value: DateTime.to_iso8601(at)},
      on_conflict: {:replace, [:value, :updated_at]},
      conflict_target: :key
    )
  end

  defp parse_mark(nil), do: nil

  defp parse_mark(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end
end
