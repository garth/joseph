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

  `prompt/1` makes Whisper's initial prompt from these, as one sentence,
  because Whisper copies the style of its prompt.
  """

  alias Joseph.{Sessions, Vault, Workspaces}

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
  [alias]}`. A missing file is an empty glossary.
  """
  def glossary do
    path = Path.join(Vault.location(:dictation), "glossary.md")

    case File.read(path) do
      {:ok, text} -> parse(text)
      {:error, _reason} -> []
    end
  end

  @doc "Reads glossary entries from the text of `glossary.md`."
  def parse(text) do
    for line <- String.split(text, ~r/\R/),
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
  `context[:session_id]`), the glossary, the repositories, the open
  tasks, then Joseph's own names. Each appears once.
  """
  def terms(context \\ %{}) do
    session = context[:session_id] && Sessions.get_session(context[:session_id])

    [
      if(session && session.name, do: [session.name], else: []),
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
  The terms the correction pass may put into a transcript: the glossary,
  the repositories and Joseph's own names. Task names are left out: they
  are phrases, not words that get misheard.
  """
  def match_terms do
    [Enum.map(glossary(), & &1.term), Enum.map(Workspaces.repos(), & &1.name), @builtin]
    |> List.flatten()
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(&String.downcase/1)
  end

  @doc """
  Misheard forms, from the glossary and from what dictation has learned
  (`Joseph.Dictation.Learned`): a list of `{heard, term}`, longest first.
  """
  def aliases do
    for %{term: term, aliases: heard} <- glossary() ++ Joseph.Dictation.Learned.aliases(),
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
  end
end
