defmodule Joseph.QuickAnswers.Names do
  @moduledoc """
  The names the server knows, for the quick lane's word list
  (`Joseph.QuickAnswers.Words`): the glossary's terms and what they are
  said as, the repositories, the open tasks, the topics of Joseph's
  conversations and Joseph's own names. A request that says one of them
  is about the user's work, so it waits for an unlock.

  This is the one place the quick lane reads anything of the user's, and
  what it reads is used to refuse and for nothing else: the names never
  go into a prompt and never into an answer. `Joseph.QuickAnswers` holds
  that in its tests.
  """

  import Ecto.Query

  alias Joseph.Dictation.Vocabulary
  alias Joseph.QuickAnswers.Phrase
  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Topics.Topic
  alias Joseph.Workspaces

  @open ~w(queued starting running waiting_input idle)

  @doc """
  Every name, spelt as a request is (`plain/1`), each once: the
  glossary's terms and aliases, the repositories, the open tasks, the
  topics and "joseph". Names of fewer than three letters are left
  out.
  """
  def list do
    # One whose entry holds a secret is a name all the same, and it goes
    # to no model from here.
    glossary = Vocabulary.known()

    # Every open task, however many there are and however old: one that is
    # left out is a name the word list lets through.
    tasks =
      Repo.all(
        from s in Session,
          where: s.kind in ["worker", "long-running"] and s.status in @open,
          where: not is_nil(s.name),
          select: s.name
      )

    [
      ["joseph"],
      Enum.map(glossary, & &1.term),
      Enum.flat_map(glossary, & &1.aliases),
      Enum.map(Workspaces.repos(), & &1.name),
      tasks,
      Repo.all(from t in Topic, select: t.name)
    ]
    |> List.flatten()
    |> Enum.map(&plain/1)
    |> Enum.reject(&(String.length(&1) < 3 or &1 == "general"))
    |> Enum.uniq()
  end

  @doc "A name as the word list compares it, spelt as a request is (`Joseph.QuickAnswers.Phrase`)."
  def plain(name), do: name |> to_string() |> Phrase.spelled()
end
