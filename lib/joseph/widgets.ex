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
  that the server keeps, and a summary of which, as data, Joseph is given
  at launch (`index_for_prompt/0`). Every write goes through
  `Joseph.Vault` under the folder's lock, so it is atomic and one at a
  time. A deleted widget moves to `.deleted/<id>-<time>/`, from where
  `restore/2` brings back the latest. At most `max_deleted` copies are
  kept, and each delete removes the oldest beyond that. They do not count
  towards `max_total_bytes`, which is for the widgets in use.

  A series is `<id>/series/<name>.csv`, one point to a line. Points are
  added with `append_data/4`, replaced whole with `set_data/3`'s `:series`
  and taken away with `remove_data/4`; a point at a time the series already
  has replaces it. A date is the start of that day in the widget's `tz`,
  or the user's zone (`Joseph.Schedules.Zone.of_user/1`).

  Pictures for `image` nodes are `<id>/images/<name>`, described in
  `data.json`, and set with `set_data/3` and `append_data/4`'s `:images`
  (`Joseph.Widgets.Images`). Their bytes count towards the widget's size
  limits, and `image/2` gives one to the web app.

  The folder is read when asked; nothing polls it yet. A widget whose
  files fail the checks is listed with its problems and no spec.

  The user's arrangement (order, width, hidden) is `layout.json` in the
  same folder (`Joseph.Widgets.Layout`), changed with `arrange/2` from the
  overlay's Arrange mode or Joseph's `arrange_widgets` tool, and `list/0`
  gives the widgets in that order.

  Limits are under `config :joseph, :widgets` (`limits/0`), and a write
  over one is refused, never trimmed. So is a write holding anything that
  `Joseph.Secrets.secret?/2` finds a secret in, or cannot scan in full.

  Every write takes three options besides its own. `dry_run: true` makes
  every check the write would make, under the folder's lock, and writes
  nothing: it is how a task's request (`Joseph.Widgets.Requests`) is
  checked when it is made. `min_interval: true` refuses the write with
  `{:rate_limited, seconds}` when the widget was written, or a widget of
  that id deleted, less than `write_interval` seconds ago (one a second
  by default), which holds the writes that come from tasks to that rate.
  `identity:`, what `identity/1` gave for the widget, refuses the write
  with `{:widget_changed, id}` when the widget has been replaced,
  restored or given a new spec since, so that a request is applied to the
  widget it was made for or not at all.

  Each change is broadcast on the `widgets` topic as `{:widget_changed,
  id}`, and each change to the arrangement as `:widgets_arranged`. The server also keeps when a widget last changed and when the
  user last opened the overlay (`marks/0`), as preferences, so that the
  header's button can show changes not yet seen on every device; those go
  out as `{:widget_marks, marks}`.
  """

  import Ecto.Query, only: [from: 2]

  alias Joseph.Preferences.Preference
  alias Joseph.Repo
  alias Joseph.Vault
  alias Joseph.Widgets.{Images, Layout, Spec, Widget}

  require Logger

  @topic "widgets"
  @index "WIDGETS.md"
  @layout "layout.json"
  @max_layout_bytes 64 * 1024
  @deleted ".deleted"

  @defaults [
    max_widgets: 100,
    max_spec_bytes: 32 * 1024,
    max_data_bytes: 64 * 1024,
    max_notes_bytes: 8 * 1024,
    max_nodes: 60,
    max_depth: 6,
    max_series_bytes: 1024 * 1024,
    max_images: 10,
    max_image_bytes: 2 * 1024 * 1024,
    max_image_side: 4096,
    max_widget_bytes: 8 * 1024 * 1024,
    max_total_bytes: 200 * 1024 * 1024,
    max_request_bytes: 256 * 1024,
    max_requests_per_minute: 10,
    max_deleted: 20,
    write_interval: 1
  ]

  @doc "The limits in force: `config :joseph, :widgets` over the defaults."
  def limits, do: Keyword.merge(@defaults, Application.get_env(:joseph, :widgets) || [])

  defp limit(key), do: Keyword.fetch!(limits(), key)

  def topic, do: @topic

  @doc """
  Runs `fun` under the widgets' lock and returns what it returns. A change
  that takes away a feeder's right to write (its schedule changed, paused,
  deleted or run again) is made so: once it has returned, no write of a
  feeder that did not see it is still under way, and every later one
  checks it under the same lock (`Joseph.Widgets.Requests.feeder/1`).
  `fun` must never call a session's process.
  """
  def exclusive(fun) when is_function(fun, 0), do: locked(fun)

  @doc """
  What binds a request to the widget it was made for: when the widget was
  made and its version, as `%{"created" => text, "version" => n}`. A
  widget deleted and made again, restored or given a new spec has another.
  Setting data keeps it.
  """
  def identity(%Widget{created: created, version: version}) do
    %{
      "created" => created && created |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "version" => version
    }
  end

  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  @doc "Where the widgets are."
  def dir, do: Vault.location(:widgets)

  # Reading ----------------------------------------------------------------

  @doc """
  Every widget, hidden ones included, in the user's order (`layout/0`):
  first those the layout names, in its order, then the rest in the order
  they were made. Each carries the user's `width` and `hidden`. A widget
  whose files cannot be read has `spec: nil` and its `problems`.
  """
  def list, do: Layout.place(layout(), Enum.map(heads_by_age(), &load_files/1))

  @doc """
  `widgets`, as `list/0` gave them, put in the user's order again after a
  change to the arrangement, without reading their files.
  """
  def arranged(widgets) when is_list(widgets) do
    widgets
    |> Enum.map(&%{&1 | width: nil, hidden: false})
    |> Enum.sort_by(&age/1)
    |> then(&Layout.place(layout(), &1))
  end

  # Every widget's `widget.md` alone, in the order they were made: enough
  # to know which there are, to order them and to index them, without
  # their data and series.
  defp heads_by_age do
    case File.ls(dir()) do
      {:ok, names} ->
        names
        |> Enum.filter(&Spec.id?/1)
        |> Enum.map(&read_head/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(&age/1)

      {:error, _reason} ->
        []
    end
  end

  defp age(widget), do: {widget.created && DateTime.to_unix(widget.created), widget.id}

  defp live_ids, do: Enum.map(heads_by_age(), & &1.id)

  @doc """
  The user's arrangement, from `layout.json` (`Joseph.Widgets.Layout`).
  With no file, or one that cannot be read, it is empty, and the widgets
  show in the order they were made.
  """
  def layout do
    with {:ok, path} <- Vault.resolve(:widgets, @layout),
         {:ok, text} <- read_text(path, @max_layout_bytes),
         {:ok, layout} <- Layout.parse(text) do
      layout
    else
      {:error, :enoent} ->
        %Layout{}

      {:error, reason} ->
        Logger.warning("The widgets' layout.json is passed over: #{inspect(reason)}")
        %Layout{}
    end
  end

  @doc "The widget `id`: `{:ok, widget}` or `{:error, :not_found}`."
  def get(id) do
    case Spec.id?(id) && read(id) do
      %Widget{} = widget -> {:ok, widget}
      _ -> {:error, :not_found}
    end
  end

  defp read(id), do: id |> read_head() |> load_files()

  # A widget's `widget.md` alone. One whose spec fails the checks has
  # `spec: nil`, its problems, and what its front matter still says of it.
  defp read_head(id) do
    with {:ok, folder} <- Vault.resolve(:widgets, id),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(folder) do
      case read_text(Path.join(folder, "widget.md"), limit(:max_spec_bytes)) do
        {:ok, text} ->
          case Widget.parse(id, text, limits()) do
            {:ok, widget} -> widget
            {:error, problems} -> Widget.put_head(%Widget{id: id, problems: problems}, text)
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

  # The data, series and images of a widget whose spec has been read.
  defp load_files(%Widget{spec: %{}} = widget),
    do: widget |> read_data() |> read_series() |> read_images()

  defp load_files(other), do: other

  # A data.json that is there but cannot be read (too big, not UTF-8, not
  # a JSON object, a link) is named and marked, so that no write replaces
  # the values it holds with only those the write gives.
  defp read_data(widget) do
    case read_file(widget.id, "data.json", limit(:max_data_bytes)) do
      {:ok, text} ->
        Widget.put_data(widget, text)

      {:error, :enoent} ->
        widget

      {:error, reason} ->
        %{
          widget
          | data_problem: reason,
            problems: widget.problems ++ [%{path: "data.json", message: reason}]
        }
    end
  end

  # A file in a widget's folder, with every folder on the way checked for
  # links as `Vault.resolve/2` does, not only the file.
  defp read_file(id, relative, max) do
    case Vault.resolve(:widgets, id <> "/" <> relative) do
      {:ok, path} -> read_text(path, max)
      {:error, _} -> {:error, "the path passes through a link, and links are not followed"}
    end
  end

  defp read_series(widget) do
    Enum.reduce(widget.spec["data"]["series"], widget, fn {name, _about}, widget ->
      case read_file(widget.id, "series/#{name}.csv", limit(:max_series_bytes)) do
        {:ok, text} ->
          Widget.put_series(widget, name, text)

        {:error, :enoent} ->
          Widget.put_series(widget, name, "")

        {:error, reason} ->
          %{
            widget
            | series: Map.put(widget.series, name, []),
              problems: widget.problems ++ [%{path: "series/#{name}.csv", message: reason}]
          }
      end
    end)
  end

  # An image data.json describes must be there, a regular file of the
  # size described; one that is not is left out and named.
  defp read_images(widget) do
    Enum.reduce(widget.images, widget, fn {name, meta}, widget ->
      bytes = meta["bytes"]

      with {:ok, path} <- Vault.resolve(:widgets, "#{widget.id}/images/#{name}"),
           {:ok, %File.Stat{type: :regular, size: ^bytes}} <- File.lstat(path) do
        widget
      else
        _ ->
          %{
            widget
            | images: Map.delete(widget.images, name),
              problems:
                widget.problems ++
                  [%{path: "images/#{name}", message: "the image is missing or has changed"}]
          }
      end
    end)
  end

  @doc """
  The image `name` of the widget `id`, for the web app: `{:ok, bytes,
  meta}`, with the type and size told again from the bytes, or `:error`.
  Only an image that `data.json` describes is given, and never through a
  link.
  """
  def image(id, name) do
    with true <- Spec.id?(id) and Images.name?(name),
         {:ok, %Widget{spec: %{}} = widget} <- get(id),
         %{} = meta <- widget.images[name],
         {:ok, path} <- Vault.resolve(:widgets, "#{id}/images/#{name}"),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, checked} <- Images.check(name, bytes, limits()) do
      {:ok, bytes, Map.merge(meta, checked)}
    else
      _ -> :error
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
  `requested_by`), `:fed_by` (the schedule that feeds it) and `:now`. Returns `{:ok, widget}` or an error:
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
        deleted_at = latest_deleted_at(id)

        cond do
          File.exists?(Path.join(dir(), id)) ->
            {:error, {:exists, id}}

          count() >= limit(:max_widgets) ->
            {:error, {:limit, "there are #{count()} widgets of #{limit(:max_widgets)} allowed"}}

          # A widget made in the second its namesake was deleted would have
          # the same `identity/1`, and a request for the old one could be
          # applied to it.
          deleted_at != nil and DateTime.compare(deleted_at, now) != :lt ->
            {:error, {:rate_limited, 1}}

          true ->
            widget = %Widget{
              id: id,
              spec: spec,
              notes: opts[:notes] || "",
              version: 1,
              created: now,
              modified: now,
              requested_by: opts[:by],
              fed_by: opts[:fed_by]
            }

            with :ok <- check_rate([deleted_at], opts),
                 {:ok, widget} <- check_spec_size(widget),
                 :ok <- check_sizes(widget, []) do
              if opts[:dry_run] do
                {:ok, widget}
              else
                with {:ok, widget} <- write_spec(widget),
                     {:ok, widget} <- write_data(widget) do
                  changed(widget, opts)
                end
              end
            end
        end
      end)
    end
  end

  @doc """
  Replaces a widget's spec, and its notes when `:notes` is given. With
  `:version`, a whole number above 0, the widget must still be at that
  version, or the answer is `{:conflict, version}`; anything else given
  as the version is refused (`{:invalid_version, given}`), never taken as
  none. A spec that drops a value the widget holds, or changes its type,
  is refused (`{:drops_data, names}`) unless `drop_data: true`, which
  then removes those values. `:fed_by` replaces the schedule that feeds
  it, and `nil` clears it; left out, it stays.

  It also repairs a widget whose `widget.md` fails the checks: the new
  spec takes the place of the old, the version, notes and the rest of the
  front matter that can still be read are carried on, and what the data
  holds is checked against the new spec, so that a value it does not
  declare, or not with that type, or a series file it does not declare,
  is lost only with `drop_data: true`.
  """
  def update(id, spec, opts \\ []) do
    now = now(opts)

    with :ok <- check_version_given(opts[:version]),
         {:ok, spec} <- check_spec(spec),
         :ok <- check_notes(opts[:notes]),
         :ok <- check_secret(spec, opts[:notes]) do
      locked(fn ->
        with {:ok, widget} <- get(id),
             :ok <- check_identity(widget, opts),
             :ok <- check_rate(written_at(widget), opts),
             :ok <- check_version(widget, opts[:version]),
             {:ok, widget, values, gone, dropped?} <-
               keep_data(widget, spec, opts[:drop_data] == true),
             :ok <- if(dropped?, do: check_data(widget), else: :ok) do
          widget = %{
            widget
            | spec: spec,
              notes: opts[:notes] || widget.notes,
              version: (widget.version || 0) + 1,
              created: widget.created || now,
              modified: now,
              requested_by: opts[:by] || widget.requested_by,
              fed_by: Keyword.get(opts, :fed_by, widget.fed_by),
              values: values,
              series: Map.drop(widget.series, gone)
          }

          # Everything is checked before anything is written, and the
          # series the spec drops are removed last, so a write refused for
          # a limit loses nothing.
          with {:ok, widget} <- check_spec_size(widget),
               :ok <- check_data_size(widget),
               :ok <- check_sizes(widget, []),
               :ok <- if(opts[:dry_run], do: :dry_run, else: :ok),
               {:ok, widget} <- write_spec(widget),
               {:ok, widget} <- if(dropped?, do: write_data(widget), else: {:ok, widget}),
               :ok <- remove_series_files(widget.id, gone) do
            changed(widget, opts)
          else
            :dry_run -> {:ok, widget}
            error -> error
          end
        end
      end)
    end
  end

  @doc """
  Sets values: each one given replaces the one held, `nil` removes it, and
  the rest stay. Each series in `:series` (a map of name to points, as
  `Joseph.Widgets.Spec.validate_points/3` takes them) is replaced whole.
  `:error` is a short message shown on the card; any write without one
  clears it. `opts`: also `:by` and `:now`.

  `:images` sets pictures (`Joseph.Widgets.Images`): a map from an
  image's name to where its bytes come from, a files area's address as
  `Images.read_source/3` takes it, or `{:bytes, binary}`, or `nil`, which
  removes the image. `:image_scope` says which files areas an address may
  name: `:any` (the default, for Joseph) or `{:task, id}`. The other
  images stay.
  """
  def set_data(id, values, opts \\ []),
    do: write_points(id, values, opts[:series] || %{}, :replace, opts)

  @doc """
  Sets values as `set_data/3` does and adds points to series. A point at a
  time a series already has replaces it. Both take `:only_if`, a function
  given the widget as it stands under the folder's lock, which must return
  `:ok` for the write to go ahead.
  """
  def append_data(id, values, series, opts \\ []),
    do: write_points(id, values, series || %{}, :append, opts)

  defp write_points(id, values, series, mode, opts) do
    now = now(opts)
    error = opts[:error]

    with :ok <- check_error(error),
         :ok <- check_secret_values(values, error) do
      locked(fn ->
        with {:ok, widget} <- get_good(id),
             :ok <- check_data(widget),
             :ok <- check_identity(widget, opts),
             :ok <- only_if(widget, opts),
             :ok <- check_rate(written_at(widget), opts),
             {:ok, values} <- check_values(values || %{}, widget),
             {:ok, points} <- check_points(series, widget),
             {:ok, images} <- check_images(opts[:images], opts[:image_scope] || :any),
             {:ok, manifest} <- image_manifest(widget, images) do
          merged =
            widget.values
            |> Map.merge(values)
            |> Map.reject(fn {_name, value} -> is_nil(value) end)

          changed_series =
            Map.new(points, fn {name, new} ->
              {name, if(mode == :append, do: Spec.tidy(widget.series[name] ++ new), else: new)}
            end)

          widget = %{
            widget
            | values: merged,
              series: Map.merge(widget.series, changed_series),
              images: manifest,
              updated_at: now,
              updated_by: opts[:by],
              error: error
          }

          with :ok <- check_sizes(widget, Map.keys(changed_series)),
               :ok <- check_data_size(widget),
               :ok <- if(opts[:dry_run], do: :dry_run, else: :ok),
               :ok <- write_series(widget, Map.keys(changed_series)),
               :ok <- write_images(widget, images),
               {:ok, widget} <- write_data(widget) do
            remove_images(widget, images)
            changed(widget, opts)
          else
            :dry_run -> {:ok, widget}
            error -> error
          end
        end
      end)
    end
  end

  @doc """
  Removes values, by name, and points: each item of `series` is a series'
  name, which empties it, or `%{"name" => name, "from" => time, "to" =>
  time}`, which takes away the points from `from` to `to`, both included
  and either left out for no bound. `opts`: `:by` and `:now`.
  """
  def remove_data(id, names, series, opts \\ []) do
    now = now(opts)

    with {:ok, names} <- removal_names(names) do
      locked(fn -> remove_locked(id, names, series, now, opts) end)
    end
  end

  defp removal_names(nil), do: {:ok, %{}}

  defp removal_names(names) when is_list(names) do
    if Enum.all?(names, &is_binary/1),
      do: {:ok, Map.new(names, &{&1, nil})},
      else: removal_names(:invalid)
  end

  defp removal_names(_names),
    do: {:error, {:invalid_data, [%{path: "/values", message: "expected a list of names"}]}}

  defp remove_locked(id, names, series, now, opts) do
    with {:ok, widget} <- get_good(id),
         :ok <- check_data(widget),
         :ok <- check_identity(widget, opts),
         :ok <- check_rate(written_at(widget), opts),
         {:ok, values} <- check_values(names, widget),
         {:ok, cuts} <- check_cuts(series || [], widget) do
      # Each cut takes its points from what the cuts before it left, so
      # two ranges of one series both go.
      changed_series =
        Enum.reduce(cuts, %{}, fn {name, from, to}, acc ->
          points = Map.get(acc, name, widget.series[name])
          Map.put(acc, name, Enum.reject(points, &inside?(&1, from, to)))
        end)

      widget = %{
        widget
        | values: Map.drop(widget.values, Map.keys(values)),
          series: Map.merge(widget.series, changed_series),
          updated_at: now,
          updated_by: opts[:by]
      }

      if opts[:dry_run] do
        {:ok, widget}
      else
        with :ok <- write_series(widget, Map.keys(changed_series)),
             {:ok, widget} <- write_data(widget) do
          changed(widget, opts)
        end
      end
    end
  end

  defp inside?({at, _v}, from, to) do
    (from == nil or DateTime.compare(at, from) != :lt) and
      (to == nil or DateTime.compare(at, to) != :gt)
  end

  defp check_cuts(list, widget) when is_list(list) do
    declared = widget.spec["data"]["series"]
    zone = zone(widget)

    {cuts, problems} =
      list
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {item, i}, {cuts, problems} ->
        path = "/series/#{i}"

        case item do
          name when is_binary(name) and is_map_key(declared, name) ->
            {[{name, nil, nil} | cuts], problems}

          %{"name" => name} = cut when is_map_key(declared, name) ->
            extra = cut |> Map.keys() |> Enum.reject(&(&1 in ["name", "from", "to"]))
            from = bound(cut["from"], zone)
            to = bound(cut["to"], zone)

            cond do
              extra != [] ->
                message =
                  "a range takes name, from and to, and no " <>
                    Enum.map_join(extra, ", ", &to_string/1)

                {cuts, [%{path: path, message: message} | problems]}

              from == :error or to == :error ->
                {cuts, [%{path: path, message: "from and to are dates or instants"} | problems]}

              true ->
                {[{name, from, to} | cuts], problems}
            end

          _other ->
            {cuts,
             [
               %{
                 path: path,
                 message:
                   "expected the name of a declared series, or " <>
                     ~s({"name": name, "from": time, "to": time})
               }
               | problems
             ]}
        end
      end)

    if problems == [],
      do: {:ok, Enum.reverse(cuts)},
      else: {:error, {:invalid_data, Enum.reverse(problems)}}
  end

  defp check_cuts(_list, _widget),
    do: {:error, {:invalid_data, [%{path: "/series", message: "expected a list"}]}}

  # An end of a range: none, or a date or an instant.
  defp bound(nil, _zone), do: nil
  defp bound(text, zone) when is_binary(text), do: Spec.instant(text, zone) || :error
  defp bound(_other, _zone), do: :error

  # Each image given, read and checked: {name, {meta, bytes}}, or {name,
  # nil} for one to remove. Every problem is reported, with its path.
  defp check_images(nil, _scope), do: {:ok, []}
  defp check_images(images, _scope) when images == %{}, do: {:ok, []}

  defp check_images(%{} = images, scope) do
    limits = limits()

    {checked, problems} =
      images
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({[], []}, fn {name, source}, {checked, problems} ->
        path = "/images/#{name}"

        result =
          cond do
            not Images.name?(name) ->
              Images.check(name, "", limits)

            is_nil(source) ->
              {:ok, nil}

            true ->
              with {:ok, bytes} <- image_bytes(source, scope, limits),
                   {:ok, meta} <- Images.check(name, bytes, limits),
                   do: {:ok, {meta, bytes}}
          end

        case result do
          {:ok, item} -> {[{name, item} | checked], problems}
          {:error, text} -> {checked, [%{path: path, message: text} | problems]}
        end
      end)

    if problems == [],
      do: {:ok, Enum.reverse(checked)},
      else: {:error, {:invalid_data, Enum.reverse(problems)}}
  end

  defp check_images(_images, _scope),
    do:
      {:error,
       {:invalid_data,
        [%{path: "/images", message: "expected an object of image name to a file's address"}]}}

  defp image_bytes({:bytes, bytes}, _scope, _limits) when is_binary(bytes), do: {:ok, bytes}
  defp image_bytes(source, scope, limits), do: Images.read_source(source, scope, limits)

  defp image_manifest(widget, images) do
    manifest =
      Enum.reduce(images, widget.images, fn
        {name, nil}, acc -> Map.delete(acc, name)
        {name, {meta, _bytes}}, acc -> Map.put(acc, name, meta)
      end)

    max = limit(:max_images)

    if map_size(manifest) > max,
      do:
        {:error,
         {:limit,
          "#{widget.id} would hold #{map_size(manifest)} images of #{max} allowed; " <>
            "remove one with null first"}},
      else: {:ok, manifest}
  end

  defp write_images(widget, images) do
    Enum.reduce_while(images, :ok, fn
      {_name, nil}, :ok ->
        {:cont, :ok}

      {name, {_meta, bytes}}, :ok ->
        case Vault.write(:widgets, "#{widget.id}/images/#{name}", bytes) do
          {:ok, _path} -> {:cont, :ok}
          error -> {:halt, error}
        end
    end)
  end

  # After data.json no longer names them.
  defp remove_images(widget, images) do
    for {name, nil} <- images,
        {:ok, path} <- [Vault.resolve(:widgets, "#{widget.id}/images/#{name}")] do
      File.rm(path)
    end

    :ok
  end

  defp check_points(series, widget) do
    case Spec.validate_points(series, widget.spec["data"]["series"], zone(widget)) do
      {:ok, points} -> {:ok, points}
      {:error, problems} -> {:error, {:invalid_data, problems}}
    end
  end

  @doc "The time zone a widget counts its days in."
  def zone(%Widget{spec: spec}) do
    spec["tz"] || elem(Joseph.Schedules.Zone.of_user(), 0)
  end

  # Each series changed must fit its own limit, the widget its limit, and
  # every widget in use together theirs. The sizes are those the files
  # will have.
  defp check_sizes(widget, names) do
    series_max = limit(:max_series_bytes)

    too_big =
      Enum.find_value(names, fn name ->
        size = byte_size(Widget.series_file(widget.series[name]))

        if size > series_max,
          do:
            "series #{inspect(name)} of #{widget.id} would be #{bytes(size)} of #{bytes(series_max)}; " <>
              "remove old points or replace it with fewer"
      end)

    size =
      byte_size(Widget.to_file(widget)) + byte_size(Widget.data_file(widget)) +
        Enum.sum(
          Enum.map(widget.series, fn {_name, points} -> byte_size(Widget.series_file(points)) end)
        ) + Enum.sum(Enum.map(widget.images, fn {_name, meta} -> meta["bytes"] end))

    total = live_bytes(widget.id) + size

    cond do
      too_big ->
        {:error, {:limit, too_big}}

      size > limit(:max_widget_bytes) ->
        {:error,
         {:limit, "#{widget.id} would be #{bytes(size)} of #{bytes(limit(:max_widget_bytes))}"}}

      total > limit(:max_total_bytes) ->
        {:error,
         {:limit, "the widgets would take #{bytes(total)} of #{bytes(limit(:max_total_bytes))}"}}

      true ->
        :ok
    end
  end

  # The bytes the widgets in use take, but `except`: every file in the
  # folder but the deleted copies, which are held to `max_deleted`.
  defp live_bytes(except) do
    case File.ls(dir()) do
      {:ok, names} ->
        names
        |> Enum.reject(&(&1 in [@deleted, except]))
        |> Enum.map(&du(Path.join(dir(), &1)))
        |> Enum.sum()

      _ ->
        0
    end
  end

  defp check_total(id, size) do
    total = live_bytes(id) + size

    cond do
      size > limit(:max_widget_bytes) ->
        {:error, {:limit, "#{id} would be #{bytes(size)} of #{bytes(limit(:max_widget_bytes))}"}}

      total > limit(:max_total_bytes) ->
        {:error,
         {:limit, "the widgets would take #{bytes(total)} of #{bytes(limit(:max_total_bytes))}"}}

      true ->
        :ok
    end
  end

  # The bytes in the files under `path`, without following links.
  defp du(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        size

      {:ok, %File.Stat{type: :directory}} ->
        case File.ls(path) do
          {:ok, names} -> names |> Enum.map(&du(Path.join(path, &1))) |> Enum.sum()
          _ -> 0
        end

      _ ->
        0
    end
  end

  defp bytes(n) when n < 1024, do: "#{n} bytes"
  defp bytes(n) when n < 1024 * 1024, do: "#{Float.round(n / 1024, 1)} KB"
  defp bytes(n), do: "#{Float.round(n / 1024 / 1024, 1)} MB"

  defp write_series(widget, names) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      result =
        case widget.series[name] do
          [] ->
            remove_series_file(widget.id, name)

          points ->
            Vault.write(:widgets, "#{widget.id}/series/#{name}.csv", Widget.series_file(points))
        end

      case result do
        {:error, _} = error -> {:halt, error}
        _ -> {:cont, :ok}
      end
    end)
  end

  defp remove_series_files(id, names) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      case remove_series_file(id, name) do
        {:error, _} = error -> {:halt, error}
        _ -> {:cont, :ok}
      end
    end)
  end

  defp remove_series_file(id, name) do
    with {:ok, path} <- Vault.resolve(:widgets, "#{id}/series/#{name}.csv") do
      case File.rm(path) do
        {:error, :enoent} -> :ok
        other -> other
      end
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
           :ok <- check_before_delete(id, opts),
           where = unique(Path.join(@deleted, "#{id}-#{stamp}")),
           {:ok, to} <- Vault.resolve(:widgets, where),
           :ok <- File.mkdir_p(Path.dirname(to)),
           :ok <- File.rename(from, to) do
        show_again(id)
        prune_deleted()
        write_index()
        broadcast({:widget_changed, id})
        {:ok, where}
      else
        {:error, {:invalid_id, _}} = error ->
          error

        {:error, {kind, _}} = error when kind in [:rate_limited, :widget_changed] ->
          error

        {:error, reason} when is_atom(reason) and reason not in [:enoent, :invalid_path] ->
          {:error, {:file, id, reason}}

        _ ->
          {:error, :not_found}
      end
    end)
  end

  # `:identity` and `:min_interval` need the widget as it stands; a plain
  # delete moves the folder whatever is in it.
  defp check_before_delete(id, opts) do
    if opts[:identity] || opts[:min_interval] do
      case get(id) do
        {:ok, widget} ->
          with :ok <- check_identity(widget, opts),
               do: check_rate(written_at(widget), opts)

        {:error, :not_found} ->
          {:error, :enoent}
      end
    else
      :ok
    end
  end

  # The oldest deleted copies beyond `max_deleted` go.
  defp prune_deleted do
    deleted_names()
    |> Enum.sort_by(fn {_id, name} -> deleted_order(name) end, :desc)
    |> Enum.drop(limit(:max_deleted))
    |> Enum.each(fn {_id, name} ->
      with {:ok, path} <- Vault.resolve(:widgets, Path.join(@deleted, name)),
           do: File.rm_rf(path)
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
                 :ok <- check_total(id, du(from)),
                 :ok <- File.rename(from, to) do
              case get_good(id) do
                {:ok, widget} ->
                  widget = %{widget | version: widget.version + 1, modified: now}
                  with {:ok, widget} <- write_spec(widget), do: changed(widget, opts)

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

  # When the latest deleted copy of `id` was deleted, to the second.
  defp latest_deleted_at(id) do
    case latest_deleted(id) do
      nil -> nil
      where -> where |> Path.basename() |> deleted_order() |> elem(0) |> deleted_at()
    end
  end

  defp deleted_order(name) do
    case Regex.run(~r/-(\d{8}T\d{6}Z)(?:-(\d+))?\z/, name) do
      [_, stamp] -> {stamp, 0}
      [_, stamp, n] -> {stamp, String.to_integer(n)}
    end
  end

  @doc """
  The widgets that have a deleted copy and none in use, the most recently
  deleted first: `%{id, title, deleted_at, where}`, with `title` `nil`
  when the copy's files fail the checks. `restore/2` brings one back.
  """
  def deleted do
    live = MapSet.new(live_ids())

    deleted_names()
    |> Enum.group_by(fn {id, _name} -> id end, fn {_id, name} -> name end)
    |> Enum.reject(fn {id, _names} -> MapSet.member?(live, id) end)
    |> Enum.map(fn {id, names} ->
      name = Enum.max_by(names, &deleted_order/1)
      where = Path.join(@deleted, name)
      {stamp, _} = deleted_order(name)

      %{
        id: id,
        title: deleted_title(id, where),
        deleted_at: deleted_at(stamp),
        where: where
      }
    end)
    |> Enum.sort_by(&{&1.deleted_at && DateTime.to_unix(&1.deleted_at), &1.id}, :desc)
  end

  # Each deleted copy as {id, folder name}.
  defp deleted_names do
    case File.ls(Path.join(dir(), @deleted)) do
      {:ok, names} ->
        for name <- names,
            [_, id] <- [Regex.run(~r/\A([a-z0-9][a-z0-9-]*?)-\d{8}T\d{6}Z(?:-\d+)?\z/, name)],
            Spec.id?(id),
            do: {id, name}

      _ ->
        []
    end
  end

  defp deleted_title(id, where) do
    with {:ok, folder} <- Vault.resolve(:widgets, where),
         {:ok, text} <- read_text(Path.join(folder, "widget.md"), limit(:max_spec_bytes)),
         {:ok, widget} <- Widget.parse(id, text, limits()) do
      widget.spec["title"]
    else
      _ -> nil
    end
  end

  defp deleted_at(stamp) do
    case Regex.run(~r/\A(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z\z/, stamp) do
      [_, y, mo, d, h, mi, se] ->
        case DateTime.from_iso8601("#{y}-#{mo}-#{d}T#{h}:#{mi}:#{se}Z") do
          {:ok, at, _} -> at
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Arranging ----------------------------------------------------------------

  @doc """
  Changes the user's arrangement in `layout.json`: each of `changes`, in
  order, as `Joseph.Widgets.Layout.arrange/3` takes them, under the
  folder's lock, so that two pages arranging at once each see the
  other's change. Returns `{:ok, widgets}`, every widget in the new order
  as `list/0` gives them, or the first error: `{:not_found, id}`,
  `{:hidden, id}` (a hidden widget cannot be moved) or `{:invalid_layout,
  text}`, and then nothing is written.

  `opts`: `:by`, who arranged (`"user"` or `"Joseph"`), and `:now`. A
  change Joseph makes sets the mark for changes not seen, as any other
  change of Joseph's does; the user's own does not. Arranging changes no
  widget's spec or version.
  """
  def arrange(changes, opts \\ []) when is_list(changes) do
    now = now(opts)

    locked(fn ->
      live = live_ids()

      result =
        Enum.reduce_while(changes, {:ok, layout()}, fn change, {:ok, layout} ->
          case Layout.arrange(layout, live, change) do
            {:ok, layout} -> {:cont, {:ok, layout}}
            error -> {:halt, error}
          end
        end)

      with {:ok, layout} <- result,
           {:ok, _layout} <- write_layout(%{layout | updated_at: now, updated_by: opts[:by]}) do
        write_index()
        if opts[:by] not in [nil, "user"], do: put_mark("widgets.changed_at", mark_at(opts))
        broadcast(:widgets_arranged)
        if opts[:by] not in [nil, "user"], do: broadcast({:widget_marks, marks()})
        {:ok, list()}
      end
    end)
  end

  # The layout keeps entries for widgets there are and for deleted ones
  # that can be restored; the rest are dropped.
  defp write_layout(layout) do
    keep = MapSet.new(live_ids() ++ Enum.map(deleted_names(), &elem(&1, 0)))
    layout = Layout.prune(layout, &MapSet.member?(keep, &1))

    with {:ok, _path} <- Vault.write(:widgets, @layout, Layout.encode(layout)),
         do: {:ok, layout}
  end

  # A deleted widget keeps its place and width in the layout, but comes
  # back shown when it is restored.
  defp show_again(id) do
    layout = layout()

    case Layout.entry_for(layout, id) do
      %{hidden: true} ->
        entries =
          Enum.map(layout.entries, fn
            %{id: ^id} = entry -> %{entry | hidden: false}
            entry -> entry
          end)

        Vault.write(:widgets, @layout, Layout.encode(%{layout | entries: entries}))

      _ ->
        :ok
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
    with {:ok, widget} <- check_spec_size(widget),
         {:ok, _path} <- Vault.write(:widgets, widget.id <> "/widget.md", Widget.to_file(widget)) do
      write_index()
      {:ok, widget}
    end
  end

  defp check_spec_size(%Widget{} = widget) do
    size = byte_size(Widget.to_file(widget))
    max = limit(:max_spec_bytes)

    if size > max,
      do:
        {:error, {:limit, "widget.md of #{widget.id} would be #{size} bytes of #{max} allowed"}},
      else: {:ok, widget}
  end

  defp write_data(%Widget{} = widget) do
    with :ok <- check_data_size(widget),
         {:ok, _path} <-
           Vault.write(:widgets, widget.id <> "/data.json", Widget.data_file(widget)),
         do: {:ok, widget}
  end

  defp check_data_size(%Widget{} = widget) do
    size = byte_size(Widget.data_file(widget))
    max = limit(:max_data_bytes)

    if size > max,
      do:
        {:error, {:limit, "data.json of #{widget.id} would be #{size} bytes of #{max} allowed"}},
      else: :ok
  end

  # With `:only_if`, a function of the widget as it is under the lock, the
  # write goes ahead only when it returns `:ok`; anything else is the
  # answer. A feeder's write checks the widget's `fed_by` so.
  defp only_if(widget, opts) do
    case opts[:only_if] do
      nil -> :ok
      check when is_function(check, 1) -> check.(widget)
    end
  end

  # With `:min_interval`, a write that comes within `write_interval`
  # seconds of the latest of `times` is refused, with the seconds to wait.
  # The times are those in the files (a widget's last change, or when a
  # widget of its id was deleted), so this holds across a restart and for
  # every path that writes. They are kept to the second, so the interval
  # is counted from the end of the second they name.
  defp check_rate(times, opts) do
    interval = limit(:write_interval)
    last = times |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)

    if opts[:min_interval] != true or interval <= 0 or last == nil do
      :ok
    else
      allowed = DateTime.add(last, interval + 1, :second)
      wait = DateTime.diff(allowed, opts[:now] || DateTime.utc_now(), :millisecond)
      if wait <= 0, do: :ok, else: {:error, {:rate_limited, div(wait + 999, 1000)}}
    end
  end

  defp written_at(%Widget{updated_at: updated, modified: modified}), do: [updated, modified]

  defp check_identity(widget, opts) do
    case opts[:identity] do
      nil ->
        :ok

      expected ->
        if identity(widget) == expected, do: :ok, else: {:error, {:widget_changed, widget.id}}
    end
  end

  defp changed(widget, opts) do
    put_mark("widgets.changed_at", mark_at(opts))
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

  # A version that is given must be one: a whole number above 0. Anything
  # else would otherwise be taken as none, and turn the check off.
  defp check_version_given(nil), do: :ok
  defp check_version_given(version) when is_integer(version) and version > 0, do: :ok
  defp check_version_given(version), do: {:error, {:invalid_version, version}}

  defp check_version(_widget, nil), do: :ok
  defp check_version(%Widget{version: version}, version), do: :ok
  defp check_version(%Widget{version: version}, _given), do: {:error, {:conflict, version}}

  # A write that would put data.json in place of one that cannot be read
  # is refused, since it would replace the values the file holds with
  # those it is given. Moving the widget aside (`delete/2`) keeps the file.
  defp check_data(%Widget{data_problem: nil}), do: :ok

  defp check_data(%Widget{id: id, data_problem: problem}),
    do: {:error, {:unreadable_data, id, problem}}

  # The widget, the values a new spec still declares with the same type,
  # the series that it no longer declares, and whether data.json has to be
  # written again without some values. Losing any value, or a series with
  # points, needs drop_data.
  defp keep_data(%Widget{spec: nil} = widget, spec, drop?), do: repair_data(widget, spec, drop?)

  defp keep_data(widget, spec, drop?) do
    declared = spec["data"]["values"]

    {kept, lost} =
      Enum.split_with(widget.values, fn {name, _value} ->
        declared[name] == widget.spec["data"]["values"][name]
      end)

    gone =
      for {name, _} <- widget.series, not Map.has_key?(spec["data"]["series"], name), do: name

    lost_names = Enum.map(lost, &elem(&1, 0)) ++ Enum.reject(gone, &(widget.series[&1] == []))

    cond do
      lost_names == [] or drop? -> {:ok, widget, Map.new(kept), gone, lost != []}
      true -> {:error, {:drops_data, Enum.sort(lost_names)}}
    end
  end

  # A widget whose spec fails the checks has no old spec to compare with,
  # so its files are read as the new spec declares them: a value data.json
  # holds that the new spec does not declare, or not with that type, and a
  # series file it does not declare, are what would be lost.
  defp repair_data(widget, spec, drop?) do
    fixed = load_files(%{widget | spec: spec, problems: []})
    lost_values = stored_values(widget.id) -- Map.keys(fixed.values)
    gone = series_files(widget.id) -- Map.keys(spec["data"]["series"])
    lost_series = Enum.filter(gone, &series_points?(widget.id, &1))

    cond do
      (lost_values == [] and lost_series == []) or drop? ->
        {:ok, fixed, fixed.values, gone, lost_values != []}

      true ->
        {:error, {:drops_data, Enum.sort(lost_values ++ lost_series)}}
    end
  end

  # The names of the values data.json holds, whatever spec declares them.
  defp stored_values(id) do
    with {:ok, text} <- read_file(id, "data.json", limit(:max_data_bytes)),
         {:ok, %{"values" => %{} = values}} <- Jason.decode(text) do
      for {name, value} <- values, value != nil, do: name
    else
      _ -> []
    end
  end

  # The series a widget's folder holds files for.
  defp series_files(id) do
    with {:ok, folder} <- Vault.resolve(:widgets, id <> "/series"),
         {:ok, names} <- File.ls(folder) do
      for name <- names,
          String.ends_with?(name, ".csv"),
          series = String.replace_suffix(name, ".csv", ""),
          Spec.slot?(series),
          do: series
    else
      _ -> []
    end
  end

  defp series_points?(id, name) do
    case read_file(id, "series/#{name}.csv", limit(:max_series_bytes)) do
      {:ok, text} -> Widget.put_series(%Widget{}, name, text).series[name] != []
      {:error, :enoent} -> false
      {:error, _} -> true
    end
  end

  # The spec's text and the notes, checked for anything that looks like a
  # secret. Each string is checked alone, so that JSON's quoting does not
  # hide one.
  defp check_secret(spec, notes), do: check_secret([notes | strings(spec)])

  defp check_secret(strings) do
    if Enum.any?(strings, &(is_binary(&1) and Joseph.Secrets.secret?(&1))),
      do: {:error, :secret},
      else: :ok
  end

  # Each value is checked as JSON with its name beside it, so that one
  # held under a secret's name is caught as well as one that looks like a
  # secret alone; the card's message the same way. What is not a map of
  # values is refused later, by `check_values/2`.
  defp check_secret_values(values, error) do
    pairs = if is_map(values), do: Enum.reject(values, fn {_n, v} -> is_nil(v) end), else: []
    pairs = if is_binary(error), do: [{"error", error} | pairs], else: pairs

    pairs
    |> Enum.map(fn {name, value} -> Jason.encode(%{to_string(name) => value}) end)
    |> Enum.flat_map(fn
      {:ok, json} -> [json]
      {:error, _} -> []
    end)
    |> check_secret()
  end

  defp strings(value) when is_binary(value), do: [value]
  defp strings(%{} = map), do: Enum.flat_map(map, fn {k, v} -> [k | strings(v)] end)
  defp strings(list) when is_list(list), do: Enum.flat_map(list, &strings/1)
  defp strings(_value), do: []

  defp now(opts), do: (opts[:now] || DateTime.utc_now()) |> DateTime.truncate(:second)

  # The marks keep the time to the microsecond, unlike the files: a change
  # made in the second the user looked must still count as one not seen.
  defp mark_at(opts), do: opts[:now] || DateTime.utc_now()

  defp broadcast(message), do: Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, message)

  # The index ----------------------------------------------------------------

  # WIDGETS.md: one line for each widget, which Joseph is given at launch.
  # It is written again whole after each change to the set or a layout.
  defp write_index do
    lines =
      for %Widget{spec: spec} = widget <- heads(), spec != nil do
        about = if spec["description"], do: ": " <> spec["description"], else: ""
        hidden = if widget.hidden, do: " (hidden)", else: ""
        fed = if widget.fed_by, do: " (fed by the schedule #{widget.fed_by})", else: ""
        "- [#{spec["title"]}](#{widget.id}/widget.md)#{hidden}#{about}#{fed}"
      end

    text =
      "# Widgets\n\nOne line for each widget, in the user's order, kept by the server.\n\n" <>
        Enum.join(lines, "\n") <> if(lines == [], do: "", else: "\n")

    Vault.write(:widgets, @index, text)
  end

  @prompt_widgets 200
  @prompt_bytes 25 * 1024

  @doc """
  The widgets for Joseph's instructions, as data, or "" when there are
  none: a JSON list, one widget to a line in the user's order, of its id,
  title, description, whether it is hidden and the schedule that feeds
  it, for the caller to fence and say what it is. A title or description
  may come from a task's request, so each is cut short and escaped so
  that no backtick, angle bracket or line break in it can end the fence or
  read as markup: it stays a JSON string. At most 200 widgets or 25 KB,
  with a last line that says so when some are left out. Only `widget.md`
  is read, not the data.
  """
  def index_for_prompt do
    entries =
      for %Widget{spec: spec} = widget <- heads(), spec != nil do
        [
          id: widget.id,
          title: cut_text(spec["title"], 80),
          description: cut_text(spec["description"], 200),
          hidden: widget.hidden == true,
          fed_by: widget.fed_by
        ]
        |> Enum.reject(fn {_key, value} -> value in [nil, false] end)
        |> Jason.OrderedObject.new()
      end

    case entries do
      [] ->
        ""

      _ ->
        {lines, _bytes} =
          entries
          |> Enum.take(@prompt_widgets)
          |> Enum.map(&prompt_json/1)
          |> Enum.reduce_while({[], 0}, fn line, {lines, bytes} ->
            bytes = bytes + byte_size(line) + 2

            if bytes > @prompt_bytes,
              do: {:halt, {lines, bytes}},
              else: {:cont, {[line | lines], bytes}}
          end)

        lines = Enum.reverse(lines)
        text = "[\n" <> Enum.join(lines, ",\n") <> "\n]"

        if length(lines) < length(entries),
          do:
            text <>
              "\n(#{length(entries) - length(lines)} more not shown. Call list_widgets for them.)",
          else: text
    end
  end

  # One widget as JSON in which a string cannot close a Markdown fence or
  # open a tag.
  defp prompt_json(entry) do
    entry
    |> Jason.encode!(escape: :javascript_safe)
    |> String.replace("`", "\\u0060")
    |> String.replace("<", "\\u003C")
    |> String.replace(">", "\\u003E")
    |> String.replace("&", "\\u0026")
  end

  defp cut_text(nil, _max), do: nil

  defp cut_text(text, max) when is_binary(text) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  defp cut_text(_other, _max), do: nil

  # Every widget's `widget.md` alone, in the user's order.
  defp heads, do: Layout.place(layout(), heads_by_age())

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
  Records that the user has seen the widgets as they were at `at` (now,
  when the overlay opens and reads them afresh), and tells every page.
  Returns the marks. The mark never goes back: a page that closes passes
  the last change it drew, which may be older than a look on another
  device. Times are kept to the microsecond, so that a change in the same
  second as a look is not taken as seen.
  """
  def mark_seen(at \\ DateTime.utc_now())

  def mark_seen(nil), do: marks()

  def mark_seen(%DateTime{} = at) do
    case marks() do
      %{seen_at: %DateTime{} = seen} = marks ->
        if DateTime.compare(at, seen) == :gt, do: put_seen(at), else: marks

      _marks ->
        put_seen(at)
    end
  end

  defp put_seen(at) do
    put_mark("widgets.seen_at", at)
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
