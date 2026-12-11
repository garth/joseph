defmodule Joseph.Dictation.Learned do
  @moduledoc """
  What dictation learns from the user, kept in the vault's `dictation`
  folder beside the glossary, in the glossary's own format, so the user
  can read, change or delete any of it.

    * `learned.md`: misheard forms. When the user retypes dictated words
      as a term of the vocabulary ("Blue Queen" as Glühwein), the pair
      goes here, as `- Glühwein: Blue Queen`, and the matcher puts it right
      the next time.
    * `rejected.md`: corrections the user undid. `- dominoes: Domino's`
      means "dominoes" is never again turned into Domino's.

  Only a term the vocabulary knows is learned, and only from one to four
  words, so a stray edit cannot teach it anything else.
  """

  alias Joseph.Dictation.Vocabulary
  alias Joseph.Vault

  @max_words 4

  @learned_head """
  # Learned by dictation

  Words dictation misheard and you retyped. Each item is a term, and after
  the colon what it was heard as. Change or delete anything here.

  """

  @rejected_head """
  # Corrections you undid

  Dictation will not make these changes again: each item is the words as
  heard, and after the colon the term it will not turn them into. Delete a
  line to allow it again.

  """

  @doc "Misheard forms: `%{term: term, aliases: [heard]}` as the glossary has them."
  def aliases, do: read("learned.md")

  @doc "Undone corrections, as a set of `{heard in lower case, term}`."
  def rejected do
    for %{term: heard, aliases: terms} <- read("rejected.md"),
        term <- terms,
        into: MapSet.new() do
      {String.downcase(heard), term}
    end
  end

  @doc """
  Learns that `heard` was `meant`, when `meant` is a term of the
  vocabulary. Returns `:ok`, or `{:error, :not_a_term}` or
  `{:error, :invalid}`.
  """
  def learn(heard, meant) do
    with {:ok, heard, term} <- valid(heard, meant) do
      update("learned.md", @learned_head, term, heard)
    end
  end

  @doc "Remembers that the user undid `heard` → `meant`."
  def reject(heard, meant) do
    with {:ok, heard, term} <- valid(heard, meant) do
      update("rejected.md", @rejected_head, heard, term)
    end
  end

  defp valid(heard, meant) when is_binary(heard) and is_binary(meant) do
    heard = heard |> String.split() |> Enum.join(" ")
    meant = String.trim(meant)
    lower = String.downcase(meant)

    cond do
      heard == "" or length(String.split(heard)) > @max_words or String.length(heard) > 60 ->
        {:error, :invalid}

      String.downcase(heard) == lower ->
        {:error, :invalid}

      true ->
        case Enum.find(Vocabulary.match_terms(), &(String.downcase(&1) == lower)) do
          nil -> {:error, :not_a_term}
          term -> {:ok, heard, term}
        end
    end
  end

  defp valid(_heard, _meant), do: {:error, :invalid}

  # Adds `value` to the item for `key`, keeping every other line as it is.
  defp update(file, head, key, value) do
    Vault.locked(:dictation, fn ->
      path = Path.join(Vault.dir(:dictation), file)
      text = if File.exists?(path), do: File.read!(path), else: head
      lines = String.split(text, "\n")

      index =
        Enum.find_index(lines, fn line ->
          case Vocabulary.parse(line) do
            [%{term: term}] -> String.downcase(term) == String.downcase(key)
            _ -> false
          end
        end)

      lines =
        case index do
          nil ->
            List.insert_at(trim_end(lines), -1, "- #{key}: #{value}") ++ [""]

          index ->
            [%{term: term, aliases: aliases}] = Vocabulary.parse(Enum.at(lines, index))

            if Enum.any?(aliases, &(String.downcase(&1) == String.downcase(value))),
              do: lines,
              else:
                List.replace_at(lines, index, "- #{term}: #{Enum.join(aliases ++ [value], ", ")}")
        end

      case Vault.write(:dictation, file, Enum.join(lines, "\n")) do
        {:ok, _path} -> :ok
        error -> error
      end
    end)
  end

  defp trim_end(lines),
    do: lines |> Enum.reverse() |> Enum.drop_while(&(&1 == "")) |> Enum.reverse()

  defp read(file) do
    case File.read(Path.join(Vault.location(:dictation), file)) do
      {:ok, text} -> Vocabulary.parse(text)
      {:error, _reason} -> []
    end
  end
end
