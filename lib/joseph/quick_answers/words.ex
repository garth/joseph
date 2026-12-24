defmodule Joseph.QuickAnswers.Words do
  @moduledoc """
  The quick lane's word list: the first of the two votes a request needs
  before a model may answer it (`Joseph.QuickAnswers`). It is code, so
  nothing a request says can talk it round.

  `refusal/2` takes a request made plain (`Joseph.QuickAnswers.Phrase`)
  and the names the server knows (`Joseph.QuickAnswers.Names`), and gives
  the reason the request is not a quick one, or `nil`. A quick request:

    * is a question, from its first word: "what", "who", "how", "is" and
      the like. An order ("send…", "remind…") and a statement are not.
    * is no longer than `max_words/0`.
    * names nobody: not the speaker ("my", "I", "we"), not Joseph
      ("you"), and no "he", "she" or "they", who are people only an
      earlier message could have named. The "you" or "I" of a question
      about how anyone does a thing ("how do you boil an egg", "how long
      should I rest a steak") is nobody, and is let past.
    * names nothing Joseph manages (tasks, mail, the calendar, files and
      so on) and nothing the server has a name for: a repository, a
      topic, an open task, a glossary term.
    * asks for no change ("send", "start", "delete", "remind").
    * does not lean on earlier talk ("again", "the last one", "what
      about").
    * needs nothing newer than a model knows ("today", "latest",
      "news"): the time, the date and the weather are answered in code
      before this list is asked.

  The list errs towards refusing. A refusal costs the user an unlock, and
  a request let through reaches a model that has none of the user's data.
  """

  @max_words 25

  @questions ~w(what who whom whose when where why how which is are was were does do did can could will
                would should has have had define spell name translate)

  @people ~w(i i'm i've i'll i'd im ive me my mine myself we we're we've we'll us our ours ourselves
             you your yours yourself you're you've youre he she him her his hers they them their theirs
             these those)

  @anyone ~r/^how (?:long |often |much |many \p{L}+ )?(?:do|does|would|should|can|could) (?:you|i|we|one)(?= )/u

  @managed ~w(task tasks worker workers workspace workspaces repository repositories repo repos mail mails
              email emails inbox message messages calendar schedule schedules meeting meetings appointment
              appointments memory memories note notes file files document documents draft drafts ticket
              tickets project projects reminder reminders contact contacts conversation conversations
              session sessions branch branches commit commits deploy deployment server servers agent agents
              todo timer alarm password passwords secret secrets token tokens account accounts vault log
              logs topic topics widget widgets status progress invoice invoices payment payments bank
              address phone photo photos location)

  @changes ~w(send start tell ask create delete remind cancel)

  @earlier ~w(again previous previously earlier another also instead continue same)
  @earlier_phrases [
    "the last",
    "that one",
    "this one",
    "the other",
    "what about",
    "how about",
    "as well",
    "go on"
  ]

  @fresh ~w(today tomorrow yesterday tonight now currently current latest recent recently news score scores
            price prices stock stocks weather forecast traffic)
  @fresh_phrases [
    "this week",
    "this month",
    "this year",
    "this morning",
    "this evening",
    "right now",
    "last night"
  ]

  @pointing ~w(that this it)

  @doc "The most words a quick request has."
  def max_words, do: @max_words

  @doc """
  Why `plain` is not a quick request, or `nil` when the list has nothing
  against it: `:empty`, `:long`, `:not_a_question`, `:person`, `:managed`,
  `:change`, `:earlier`, `:fresh` or `:name`. `names` is a list of names
  in lower case, each one or more words.
  """
  def refusal(plain, names \\ []) when is_binary(plain) do
    words = String.split(plain)
    bare = Enum.map(words, &String.replace_suffix(&1, "'s", ""))
    # "How do you spell it" and "how do I boil an egg" are about nobody.
    spoken = plain |> String.replace(@anyone, "how") |> String.split()

    cond do
      words == [] -> :empty
      length(words) > @max_words -> :long
      hd(words) not in @questions -> :not_a_question
      any?(spoken, @people) -> :person
      any?(bare, @managed) -> :managed
      any?(words, @changes) -> :change
      any?(words, @earlier) or phrase?(plain, @earlier_phrases) or pointing?(words) -> :earlier
      any?(bare, @fresh) or phrase?(plain, @fresh_phrases) -> :fresh
      names?(plain, names) -> :name
      true -> nil
    end
  end

  @doc """
  Whether `plain` says one of `names`, with or without a possessive on
  either side, and whether or not the apostrophe was written ("Zebs
  ledger" for "Zeb's ledger").
  """
  def names?(plain, names) do
    names = Enum.flat_map(names, &spellings/1)
    Enum.any?(spellings(plain), &phrase?(&1, names))
  end

  defp spellings(text) do
    bare = text |> String.split() |> Enum.map_join(" ", &String.replace_suffix(&1, "'s", ""))
    Enum.uniq([text, bare, String.replace(text, "'", "")])
  end

  @doc """
  Whether any of `words` is one the list refuses for what it is about (a
  person, the user's things, a change, earlier talk or the present), or
  together they hold one of `names`.
  """
  def listed?(words, names) when is_list(words) do
    bare = Enum.map(words, &String.replace_suffix(&1, "'s", ""))
    refused = @people ++ @managed ++ @changes ++ @earlier ++ @fresh ++ @pointing

    any?(words, refused) or any?(bare, refused) or names?(Enum.join(words, " "), names)
  end

  defp any?(words, list), do: Enum.any?(words, &(&1 in list))

  # Whether any of the phrases is in the text as whole words.
  defp phrase?(plain, phrases) do
    padded = " " <> plain <> " "
    Enum.any?(phrases, &(&1 != "" and String.contains?(padded, " " <> &1 <> " ")))
  end

  # "That", "this" and "it" point at earlier talk when a request is short
  # or ends on them ("what is that", "who wrote it"). In a longer one they
  # are mostly grammar ("is it true that bats are blind"), which the model
  # judges.
  defp pointing?(words),
    do: any?(words, @pointing) and (length(words) <= 4 or List.last(words) in @pointing)
end
