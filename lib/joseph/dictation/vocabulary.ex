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

  # Whisper reads at most 224 tokens of prompt. Names cost more tokens per
  # letter than prose, so this keeps well under.
  @max_prompt 600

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
  Whisper's initial prompt for `context`: one sentence that names the
  terms, cut to fit.
  """
  def prompt(context \\ %{}) do
    # The sentence names Joseph already.
    case Enum.reject(terms(context), &(String.downcase(&1) == "joseph")) do
      [] ->
        ""

      terms ->
        {kept, _length} =
          Enum.reduce_while(terms, {[], 0}, fn term, {kept, length} ->
            length = length + String.length(term) + 2

            if length > @max_prompt,
              do: {:halt, {kept, length}},
              else: {:cont, {[term | kept], length}}
          end)

        "A message to Joseph about " <> Enum.join(Enum.reverse(kept), ", ") <> "."
    end
  end

  defp open_tasks do
    [kinds: ["worker", "long-running"], order: :newest, limit: 20]
    |> Sessions.list_sessions()
    |> Enum.filter(&(&1.status in @open and is_binary(&1.name)))
    |> Enum.take(6)
    |> Enum.map(& &1.name)
  end
end
