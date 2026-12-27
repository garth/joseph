defmodule Joseph.Workspaces.IconFinder do
  @moduledoc """
  Finds a project's own favicon, for `Joseph.Workspaces.Icons`.

  It looks in the folders a web project keeps its public files in
  (`public`, `static`, `priv/static`, `app/static`, `src/lib/assets` and
  the like, and the project's root), and in their `images`, `icons` and
  `img` folders, for files named as favicons are: `favicon.svg`,
  `favicon.ico`, `favicon-32.png`, `icon.svg`, `icon-512.png`,
  `apple-touch-icon.png`, `android-chrome-192x192.png`. It also reads the
  icons that a web app manifest (`manifest.json`, `*.webmanifest`) lists
  and the `<link rel="icon">` of an `index.html` or `app.html` in those
  folders. Nothing is looked for deeper than that, and nothing outside the
  project is read: a link is never followed, to a file or to a folder on
  the way (`Joseph.VerifiedFile`). The work is bounded: at most
  `@max_pages` pages and manifests are read, `@max_refs` icons taken from
  each, and `@max_reads` pictures read, and an address that names no file
  takes no place among them.

  Every file found is checked as any icon is (`Joseph.Workspaces.IconImage`),
  and of those that pass, an SVG is taken first, since it is sharp at any
  size, and then the raster picture with the largest side. A maskable icon
  is left out, since it is drawn on a wide background to be cut down.
  """

  require Logger

  alias Joseph.VerifiedFile
  alias Joseph.Workspaces.IconImage

  @roots [
    "",
    "public",
    "static",
    "priv/static",
    "assets",
    "assets/static",
    "app",
    "app/static",
    "app/public",
    "src",
    "src/assets",
    "src/lib/assets",
    "src/app",
    "web",
    "www",
    "docs",
    "docs/assets"
  ]
  @subdirs ["", "images", "icons", "img", "images/icon", "images/icons"]

  # The folders an address that starts with `/` may be served from.
  @web_roots ["public", "static", "priv/static", "app/static", "app/public", "assets", ""]

  @name ~r/\A(?:favicon|icon|apple-touch-icon|android-chrome)(?:[-_.]?\d+(?:x\d+)?)?\.(?:svg|png|ico)\z/i
  @pages ~w(index.html app.html)
  @manifests ~w(manifest.json manifest.webmanifest site.webmanifest app.webmanifest)
  @extensions ~w(.svg .png .ico .webp .jpg .jpeg .gif)

  # The most pictures read for one project, the most pages and manifests
  # read for the icons they name, and the most icons taken from each.
  @max_reads 40
  @max_pages 8
  @max_refs 16
  @read_timeout 5_000
  # How long the check of one file found may take.
  @check_timeout 2_000

  @doc """
  The best favicon in the folder `root`: `{:ok, icon}`, with `icon` as
  `Joseph.Workspaces.IconImage.check/1` gives it and `:origin`, the file's
  path in the project, or `:none`.
  """
  def find(root) when is_binary(root) do
    root
    |> candidates()
    |> Enum.flat_map(&read(root, &1))
    |> best()
  end

  @doc """
  The files in `root` that may be its favicon, as lists of path segments,
  best first: at most `@max_reads` of them, each a regular file reached
  through real folders. The list is made lazily, so no more pages and
  manifests are read than it takes to fill it, and never more than
  `@max_pages`.
  """
  def candidates(root) do
    dirs = Enum.uniq(for r <- @roots, s <- @subdirs, do: join(r, s))

    named =
      Stream.flat_map(dirs, fn dir ->
        for name <- list(root, dir),
            Regex.match?(@name, name),
            not maskable?(name),
            path = segments(join(dir, name)),
            regular?(root, path),
            do: path
      end)

    linked =
      @roots
      |> Stream.flat_map(fn dir ->
        for name <- list(root, dir), name in @pages or name in @manifests, do: {dir, name}
      end)
      |> Stream.take(@max_pages)
      |> Stream.flat_map(fn {dir, name} -> linked(root, dir, name) end)

    linked
    |> Stream.concat(named)
    |> Stream.uniq()
    |> Enum.take(@max_reads)
  end

  defp best([]), do: :none

  defp best(found) do
    {icon, _index} =
      found
      |> Enum.with_index()
      |> Enum.max_by(fn {icon, index} ->
        {if(icon.type == "image/svg+xml", do: 1, else: 0), min(icon.width || 0, icon.height || 0),
         -index}
      end)

    {:ok, icon}
  end

  defp read(root, segments) do
    case VerifiedFile.read_whole(root, segments, IconImage.max_bytes(), timeout: @read_timeout) do
      {:ok, bytes} ->
        case check(bytes) do
          {:ok, icon} -> [Map.put(icon, :origin, Enum.join(segments, "/"))]
          _ -> []
        end

      _ ->
        []
    end
  end

  @doc """
  `Joseph.Workspaces.IconImage.check/1` of `bytes` in a process of its
  own, for at most `check_timeout` milliseconds of
  `config :joseph, :workspace_icons`. Returns what the check gives, or
  `:failed` when it crashed or took too long, which the log then says.
  """
  def check(bytes) do
    timeout =
      :joseph
      |> Application.get_env(:workspace_icons, [])
      |> Keyword.get(:check_timeout, @check_timeout)

    task =
      Task.Supervisor.async_nolink(Joseph.Workspaces.IconSupervisor, fn ->
        try do
          IconImage.check(bytes)
        rescue
          error -> {:failed, Joseph.Failure.describe(:error, error, __STACKTRACE__)}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:failed, what}} ->
        Logger.warning("The check of an icon of #{size(bytes)} bytes failed: #{what}")
        :failed

      {:ok, result} ->
        result

      _ ->
        Logger.warning(
          "The check of an icon of #{size(bytes)} bytes was stopped after #{timeout} ms"
        )

        :failed
    end
  end

  defp size(bytes), do: if(is_binary(bytes), do: byte_size(bytes), else: 0)

  # The names in the folder `dir` of the project, when it and every folder
  # on the way to it is a real folder, not a link.
  defp list(root, dir) do
    if real_dirs?(root, segments(dir)) do
      case File.ls(Path.join([root | segments(dir)])) do
        {:ok, names} -> Enum.sort(names)
        _ -> []
      end
    else
      []
    end
  end

  defp real_dirs?(root, parts) do
    parts
    |> Enum.scan(root, &Path.join(&2, &1))
    |> Enum.all?(&match?({:ok, %File.Stat{type: :directory}}, File.lstat(&1)))
  end

  defp maskable?(name), do: String.contains?(String.downcase(name), "mask")

  defp join("", name), do: name
  defp join(dir, ""), do: dir
  defp join(dir, name), do: dir <> "/" <> name

  defp segments(path), do: String.split(path, "/", trim: true)

  # The icons a page or a manifest names, as paths in the project.
  defp linked(root, dir, name) do
    case VerifiedFile.read_whole(root, segments(join(dir, name)), 256 * 1024,
           timeout: @read_timeout
         ) do
      {:ok, text} ->
        refs = if name in @manifests, do: manifest_refs(text), else: page_refs(text)

        for ref <- Enum.take(refs, @max_refs),
            path = resolve(root, dir, ref),
            regular?(root, path),
            do: path

      _ ->
        []
    end
  end

  defp manifest_refs(text) do
    case Jason.decode(text) do
      {:ok, %{"icons" => icons}} when is_list(icons) ->
        for %{"src" => src} = icon <- icons,
            is_binary(src),
            not maskable_purpose?(icon["purpose"]),
            do: src

      _ ->
        []
    end
  end

  # A purpose is a string of words; a list or anything else is read as
  # leniently as a browser would, and never stops the search.
  defp maskable_purpose?(purpose) when is_binary(purpose),
    do: String.contains?(purpose, "maskable")

  defp maskable_purpose?(purpose) when is_list(purpose),
    do: Enum.any?(purpose, &maskable_purpose?/1)

  defp maskable_purpose?(_purpose), do: false

  @link ~r/<link\b[^>]*>/is
  @rel ~r/\brel\s*=\s*["']([^"']*)["']/i
  @href ~r/\bhref\s*=\s*["']([^"']*)["']/i

  defp page_refs(text) do
    for [tag] <- Regex.scan(@link, text),
        [rel] <- [Regex.run(@rel, tag, capture: :all_but_first) || [""]],
        rel
        |> String.downcase()
        |> String.split()
        |> Enum.any?(&(&1 in ~w(icon apple-touch-icon))),
        [href] <- [Regex.run(@href, tag, capture: :all_but_first)],
        do: href
  end

  # The path in the project of an address on a page or in a manifest in
  # `dir`: one that starts with `/` is looked for in the folders a site is
  # served from, any other beside the file. An address on another site,
  # or written into the page, names nothing here.
  defp resolve(root, dir, ref) do
    ref =
      ref
      |> String.replace("%sveltekit.assets%", "")
      |> String.split(["?", "#"], parts: 2)
      |> hd()
      |> String.trim()

    cond do
      ref == "" or String.contains?(ref, ":") or String.starts_with?(ref, "//") ->
        nil

      Path.extname(ref) |> String.downcase() |> then(&(&1 not in @extensions)) ->
        nil

      String.starts_with?(ref, "/") ->
        [dir | @web_roots]
        |> Enum.map(&clean(join(&1, ref)))
        |> Enum.find(&(&1 && regular?(root, &1)))

      true ->
        clean(join(dir, ref))
    end
  end

  # A regular file at `segments`, reached through real folders only.
  defp regular?(root, segments) do
    {folders, _name} = Enum.split(segments, -1)

    real_dirs?(root, folders) and
      match?({:ok, %File.Stat{type: :regular}}, File.lstat(Path.join([root | segments])))
  end

  # Only a path with no `.` or `..` part is taken.
  defp clean(path) do
    parts = path |> String.split("/", trim: true) |> Enum.reject(&(&1 == "."))
    if parts != [] and ".." not in parts, do: parts
  end
end
