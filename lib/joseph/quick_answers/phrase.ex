defmodule Joseph.QuickAnswers.Phrase do
  @moduledoc """
  A spoken request made plain, for the quick lane's parsers and word list
  (`Joseph.QuickAnswers`): lower case, no punctuation but what a number
  needs, contractions written out, symbols as words, and nothing of the
  ways a request is opened or closed out of politeness ("hey Joseph, can
  you tell me … please").

  Nothing here reads anything but the text it is given.
  """

  @openers [
    "hey joseph",
    "hi joseph",
    "hello joseph",
    "ok joseph",
    "okay joseph",
    "joseph",
    "hey",
    "hi",
    "hello",
    "ok",
    "okay",
    "so",
    "please",
    "quick question",
    "can you tell me",
    "could you tell me",
    "can you please tell me",
    "could you please tell me",
    "would you tell me",
    "will you tell me",
    "can you",
    "could you",
    "would you",
    "will you",
    "tell me",
    "do you know",
    "i would like to know",
    "i want to know",
    "i wonder"
  ]

  @closers ["please", "thanks", "thank you", "joseph", "right now"]

  @written %{
    "what's" => "what is",
    "whats" => "what is",
    "what're" => "what are",
    "who's" => "who is",
    "how's" => "how is",
    "where's" => "where is",
    "when's" => "when is",
    "it's" => "it is",
    "that's" => "that is",
    "there's" => "there is",
    "how're" => "how are",
    "who're" => "who are"
  }

  @doc """
  The request in plain words, or `""` when nothing is left of it.

      iex> Joseph.QuickAnswers.Phrase.plain("Hey Joseph, what's 15% of 80, please?")
      "what is 15 percent of 80"
  """
  def plain(text) when is_binary(text), do: text |> spelled() |> strip()

  @doc """
  `text` spelt as `plain/1` spells a request, with nothing taken off its
  ends. A name that a request is searched for is spelt with this, so that
  both write "C++" and "Zeb's" the same way.

      iex> Joseph.QuickAnswers.Phrase.spelled("Please port Zeb’s C++")
      "please port zeb's c plus plus"
  """
  def spelled(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.replace(["’", "‘", "`"], "'")
    |> symbols()
    |> String.replace(~r/[^\p{L}\p{N}\s'.]/u, " ")
    # A full stop stays only between two digits.
    |> String.replace(~r/(?<!\d)\.|\.(?!\d)/u, " ")
    |> String.split()
    |> Enum.map(&String.trim(&1, "'"))
    |> Enum.reject(&(&1 == ""))
    |> Enum.flat_map(&String.split(Map.get(@written, &1, &1)))
    |> Enum.join(" ")
  end

  @doc "The words of a plain request."
  def words(plain), do: String.split(plain)

  defp symbols(text) do
    text
    # 1,000 and 12,345.6 lose their commas.
    |> String.replace(~r/(?<=\d),(?=\d{3}(?!\d))/u, "")
    |> String.replace("%", " percent ")
    |> String.replace("°", " degrees ")
    |> String.replace(["×", "*"], " times ")
    |> String.replace("÷", " divided by ")
    |> String.replace("+", " plus ")
    |> String.replace("=", " equals ")
    |> String.replace("^", " to the power of ")
    |> String.replace(~r/(?<=\d)\s*\/\s*(?=\d)/u, " divided by ")
    |> String.replace(~r/(?<=\d)\s*x\s*(?=\d)/u, " times ")
    |> String.replace(~r/(?<=\d)\s*[-−–]\s*(?=\d)/u, " minus ")
    |> String.replace(~r/\s[-−–]\s*(?=\d)/u, " minus ")
    |> String.replace(~r/(?<=\p{L})-(?=\p{L})/u, " ")
  end

  defp strip(plain) do
    stripped = plain |> strip_from(@openers, :start) |> strip_from(@closers, :end)
    if stripped == plain, do: plain, else: strip(stripped)
  end

  defp strip_from(plain, phrases, side) do
    Enum.reduce_while(phrases, plain, fn phrase, plain ->
      case side do
        :start ->
          cond do
            plain == phrase -> {:halt, ""}
            String.starts_with?(plain, phrase <> " ") -> {:halt, cut(plain, phrase, :start)}
            true -> {:cont, plain}
          end

        :end ->
          cond do
            plain == phrase -> {:halt, ""}
            String.ends_with?(plain, " " <> phrase) -> {:halt, cut(plain, phrase, :end)}
            true -> {:cont, plain}
          end
      end
    end)
  end

  defp cut(plain, phrase, :start),
    do:
      plain
      |> binary_part(byte_size(phrase), byte_size(plain) - byte_size(phrase))
      |> String.trim()

  defp cut(plain, phrase, :end),
    do: plain |> binary_part(0, byte_size(plain) - byte_size(phrase)) |> String.trim()
end
