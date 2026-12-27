defmodule Joseph.Dictation.Vocabulary do
  @moduledoc """
  The words dictation should expect: the glossary the user keeps, the
  names Joseph itself uses, the listed repositories and the names of open
  tasks.

  The glossary is `glossary.md` in the vault's `dictation` folder. Each
  list item is a term, and words after a colon are what it tends to be
  misheard as, separated by commas:

      # Dictation glossary

      - LiveView
      - Glühwein: Blue Queen, glue vine
      - khal: cowl

  Anything that is not a list item is left alone, so the file can explain
  itself.

  A workspace can have a glossary of its own, in the same format, at
  `dictation/workspaces/<name>.md` in the vault, where `<name>` is the
  repository's name (a `repo` workspace) or the folder name of a named
  workspace. When the user dictates into a task with such a workspace, its
  terms come first, then the terms harvested from the workspace
  (`harvest/1`), then the global glossary. Joseph's own conversation has no
  workspace and keeps the global vocabulary alone.

  `prompt/1` makes Whisper's initial prompt from these, as one sentence,
  because Whisper copies the style of its prompt.
  """

  require Logger

  alias Joseph.Dictation.Matcher
  alias Joseph.{Secrets, Sessions, Vault, VerifiedFile, Workspaces}

  # Names that come up in any conversation with Joseph.
  @builtin ~w(Joseph LiveView Phoenix Elixir NixOS nixos-rebuild systemd tailnet Claude Fable Opus Sonnet Haiku)

  # Whisper reads at most 224 tokens of prompt and keeps the end of a
  # longer one, which would lose the terms that matter most. Names cost two
  # or three letters a token, so 380 letters stays well under. Measured
  # with whisper-server 1.9.5: 588 letters of identifier-like names were
  # already too many.
  @max_prompt 380

  @open ~w(queued starting running waiting_input idle)

  @doc "Joseph's own names, which are always in the vocabulary."
  def builtin, do: @builtin

  @doc """
  The glossary's entries, in the file's order: `%{term: term, aliases:
  [alias]}`, without one that holds a secret. A missing file is an empty
  glossary.
  """
  def glossary, do: checked(known())

  @doc """
  Every entry of the glossary's file, one that holds a secret too. It is
  for the quick lane, which refuses a request that says one of these
  names (`Joseph.QuickAnswers.Names`) and so must not lose any. It is
  only ever compared with: `glossary/0` is what may go to a model.
  """
  def known do
    path = Path.join(Vault.location(:dictation), "glossary.md")

    case File.read(path) do
      {:ok, text} -> parse(text)
      {:error, _reason} -> []
    end
  end

  # The glossaries go to the speech and correction models, so an entry
  # with a secret in its term or its aliases is left out, as the task
  # names are (`task_names/1`).
  defp checked(entries) do
    Enum.reject(entries, fn %{term: term, aliases: aliases} ->
      Secrets.secret?(Enum.join([term | aliases], "\n"))
    end)
  end

  # Files a workspace's terms are harvested from, the most bytes read of
  # each, and how many terms a harvest gives.
  @harvest_files ~w(README.md CLAUDE.md AGENTS.md)
  @harvest_bytes 100_000
  @harvest_terms 12

  # All capitals that are words of ordinary documents, not names.
  @not_acronyms ~w(README TODO NOTE API URL HTTP HTTPS JSON YAML HTML CSS SQL CLI UI UX OK AND NOT THE FOR YES
                   MIT GPL PR CI ID IDS TL DR FAQ ASAP USB RAM CPU GPU OS PDF PNG SVG XML TCP UDP DNS)

  @doc """
  The glossary of the session's workspace: `%{term: term, aliases:
  [alias]}` entries from `dictation/workspaces/<name>.md`, without one
  that holds a secret, or `[]` when the session has no workspace or the
  file is missing.
  """
  def workspace_glossary(context \\ %{}) do
    with {key, _path} <- workspace(context),
         {:ok, path} <- Vault.resolve(:dictation, Path.join("workspaces", key <> ".md")),
         {:ok, text} <- File.read(path) do
      text |> parse() |> checked()
    else
      _none -> []
    end
  end

  @doc """
  Terms harvested from the workspace of the session in `context`: the
  acronyms and names in `README.md`, `CLAUDE.md` and `AGENTS.md` (capitals
  of two to six letters used at least twice, CamelCase words, and
  uncommon capitalised words of headings), the most used first, at most a
  dozen. Cached for as long as the files stay as they are. Only a regular
  file in the workspace's folder is read, never a link (`Joseph.VerifiedFile`),
  and a line that holds a secret gives no term. The terms are a help and
  no more, so a failure here gives none and never stops a dictation.
  """
  def harvest(context \\ %{}) do
    case workspace(context) do
      {_key, path} -> harvest_path(path)
      nil -> []
    end
  rescue
    error ->
      Logger.warning(
        "Dictation: no terms from the workspace's files: " <>
          Joseph.Failure.describe(:error, error, __STACKTRACE__)
      )

      []
  end

  # {key, directory} of the session's workspace, or nil.
  defp workspace(context) do
    with id when is_binary(id) <- context[:session_id],
         %{workspace_id: wid} when is_binary(wid) <- Sessions.get_session(id),
         %{type: type, path: path} = workspace when type in ["repo", "named"] <-
           Workspaces.get(wid),
         key when is_binary(key) <-
           if(type == "repo", do: workspace.repo, else: path && Path.basename(path)),
         true <- key != "" and key not in [".", ".."] and not String.contains?(key, ["/", "\\"]) do
      {key, path}
    else
      _none -> nil
    end
  end

  defp harvest_path(nil), do: []

  defp harvest_path(dir) do
    files =
      for name <- @harvest_files,
          path = Path.join(dir, name),
          {:ok, %{type: :regular, mtime: mtime, size: size}} <- [File.lstat(path, time: :posix)],
          do: {path, mtime, size}

    key = {__MODULE__, :harvest, files}

    case :persistent_term.get(key, nil) do
      nil ->
        heads = Enum.map(files, &read_head/1)
        terms = heads |> Enum.map(&(&1 || "")) |> Enum.join("\n") |> harvest_text()

        # Old entries for the same files go when the files change.
        for {{__MODULE__, :harvest, _} = old, _} <- :persistent_term.get(),
            old != key,
            elem(old, 2) |> Enum.map(&elem(&1, 0)) == Enum.map(files, &elem(&1, 0)),
            do: :persistent_term.erase(old)

        # A file that could not be read may be readable next time with the
        # same date and size, so what was found without it is not kept.
        if nil not in heads, do: :persistent_term.put(key, terms)
        terms

      terms ->
        terms
    end
  end

  defp read_head({path, _mtime, _size}) do
    with {:ok, file} <- VerifiedFile.open(Path.dirname(path), [Path.basename(path)]),
         read = VerifiedFile.pread(file, 0, @harvest_bytes),
         :ok <- VerifiedFile.close(file),
         {:ok, text} <- read do
      # A file that is not text has no terms, however often it is read.
      if String.valid?(text), do: text, else: ""
    else
      _unread -> nil
    end
  end

  @doc false
  def harvest_text(text) do
    # The terms go to the speech and correction models, as the glossary's
    # do (`checked/1`), so a line that holds a secret gives none.
    lines = text |> String.split(~r/\R/u) |> Enum.reject(&Secrets.secret?/1)
    text = Enum.join(lines, "\n")

    heading_words =
      for line <- lines,
          [_, heading] <- [Regex.run(~r/^\s*\#{1,6}\s+(.+)$/, line)],
          [word] <- Regex.scan(~r/\b[A-Z][A-Za-z0-9]{3,}\b/u, heading),
          not Matcher.common?(String.downcase(word)),
          do: word

    acronyms =
      for [word] <- Regex.scan(~r/\b[A-Z][A-Z0-9]{1,5}\b/u, text),
          word not in @not_acronyms,
          do: word

    camel =
      for [word] <- Regex.scan(~r/\b[A-Z][a-z0-9]+[A-Z][A-Za-z0-9]*\b/u, text), do: word

    counts = Enum.frequencies(acronyms ++ camel ++ heading_words)
    # An acronym once is more likely a shout than a name.
    acronym? = &Regex.match?(~r/^[A-Z][A-Z0-9]+$/, &1)

    counts
    |> Enum.filter(fn {word, n} -> n >= 2 or not acronym?.(word) end)
    |> Enum.reject(fn {word, _n} -> identifier?(word) end)
    |> Enum.sort_by(fn {word, n} -> {-n, word} end)
    |> Enum.take(@harvest_terms)
    |> Enum.map(&elem(&1, 0))
  end

  @doc "Reads glossary entries from the text of `glossary.md`."
  def parse(text) do
    # Split on the line ends by name: `\R` without `u` reads bytes, and cuts
    # a letter such as Å in two. A line that is not UTF-8 gives no entry.
    for line <- String.split(text, ~r/\r\n|\n|\r/),
        String.valid?(line),
        [_, item] <- [Regex.run(~r/^\s*[-*+]\s+(.+?)\s*$/u, line)],
        entry = entry(item),
        entry != nil,
        do: entry
  end

  defp entry(item) do
    {term, aliases} =
      case String.split(item, ":", parts: 2) do
        [term, aliases] -> {term, String.split(aliases, ",")}
        [term] -> {term, []}
      end

    term = String.trim(term)
    aliases = aliases |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    if term == "", do: nil, else: %{term: term, aliases: aliases}
  end

  @doc """
  Every term, most likely first: the task the user is looking at (from
  `context[:session_id]`), its workspace's glossary and harvested terms,
  the glossary, the repositories, the open tasks, then Joseph's own
  names. Each appears once.
  """
  def terms(context \\ %{}) do
    session = context[:session_id] && Sessions.get_session(context[:session_id])

    [
      if(session && session.name, do: task_names([session.name]), else: []),
      Enum.map(workspace_glossary(context), & &1.term),
      harvest(context),
      Enum.map(glossary(), & &1.term),
      Enum.map(Workspaces.repos(), & &1.name),
      open_tasks(),
      @builtin
    ]
    |> List.flatten()
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(&String.downcase/1)
  end

  @doc """
  The terms the correction pass may put into a transcript: the
  workspace's glossary and harvested terms, the glossary, the
  repositories, Joseph's own names and the names of open tasks, with the
  identifier-like ones left out as in `prompt/1`.
  """
  def match_terms(context \\ %{}) do
    [
      Enum.map(workspace_glossary(context), & &1.term),
      harvest(context),
      Enum.map(glossary(), & &1.term),
      Enum.map(Workspaces.repos(), & &1.name),
      @builtin,
      Enum.reject(open_tasks(), &identifier?/1)
    ]
    |> List.flatten()
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(&String.downcase/1)
  end

  @doc """
  The match terms that nobody chose: the names of open tasks and the
  workspace's harvested terms, without those the glossaries, the
  repositories or Joseph's own names give too. A transcript that sounds
  like one is changed only when the local model agrees
  (`Joseph.Dictation.Matcher.candidates/3`), since ordinary speech
  sounds like a task's name ("fix the logging") far more often than it
  means it.
  """
  def unsure_terms(context \\ %{}) do
    chosen =
      [
        Enum.map(workspace_glossary(context), & &1.term),
        Enum.map(glossary(), & &1.term),
        Enum.map(Workspaces.repos(), & &1.name),
        @builtin
      ]
      |> List.flatten()
      |> MapSet.new(&String.downcase(String.trim(&1)))

    (harvest(context) ++ open_tasks())
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&MapSet.member?(chosen, String.downcase(&1)))
  end

  @doc """
  Misheard forms, from the glossary and from what dictation has learned
  (`Joseph.Dictation.Learned`): a list of `{heard, term}`, longest first.
  """
  def aliases(context \\ %{}) do
    entries =
      workspace_glossary(context) ++ glossary() ++ checked(Joseph.Dictation.Learned.aliases())

    for %{term: term, aliases: heard} <- entries,
        alias <- heard do
      {alias, term}
    end
    |> Enum.uniq_by(fn {heard, _term} -> String.downcase(heard) end)
    |> Enum.sort_by(fn {heard, _term} -> -String.length(heard) end)
  end

  @doc """
  Whisper's initial prompt for `context`: one sentence that names the
  terms, most likely first, with as many as fit. Terms that look like
  identifiers (`a_b`, paths, hashes, names with several hyphens such as
  branch names) are left out: they pull Whisper towards writing hyphens.
  """
  def prompt(context \\ %{}) do
    # The sentence names Joseph already.
    terms =
      context
      |> terms()
      |> Enum.reject(&(String.downcase(&1) == "joseph" or identifier?(&1)))

    {kept, _length} =
      Enum.reduce(terms, {[], 0}, fn term, {kept, length} ->
        longer = length + String.length(term) + 2
        if longer > @max_prompt, do: {kept, length}, else: {[term | kept], longer}
      end)

    case kept do
      [] -> ""
      kept -> "A message to Joseph about " <> Enum.join(Enum.reverse(kept), ", ") <> "."
    end
  end

  @doc "Whether a term looks like an identifier rather than a word or a name."
  def identifier?(term) do
    String.length(term) > 40 or
      String.contains?(term, ["_", "/", "\\", "@", "=", "#", "<", ">"]) or
      Enum.any?(String.split(term), fn word ->
        length(String.split(word, "-")) > 3 or
          (not String.contains?(term, " ") and length(String.split(word, "-")) > 2) or
          Regex.match?(~r/^[0-9a-f]{7,}$/i, word) or
          (Regex.match?(~r/[a-z][0-9]|[0-9][a-z]/i, word) and
             not Regex.match?(~r/^[A-Za-z]+[0-9.]*$/, word))
      end)
  end

  defp open_tasks do
    [kinds: ["worker", "long-running"], order: :newest, limit: 20]
    |> Sessions.list_sessions()
    |> Enum.filter(&(&1.status in @open and is_binary(&1.name)))
    |> Enum.take(6)
    |> Enum.map(& &1.name)
    |> task_names()
  end

  # Task names are written by agents and people, and they go to the
  # models: Whisper's prompt and the correction's glossary. A name that
  # holds a secret, or could not be scanned, is left out whole, since a
  # masked one would put "[redacted]" in the prompt.
  defp task_names(names), do: Enum.reject(names, &Secrets.secret?/1)
end
