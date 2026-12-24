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
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Topics.Topic
  alias Joseph.Workspaces

  @open ~w(queued starting running waiting_input idle)

  @doc """
  Every name, in lower case with its punctuation taken out, each once:
  the glossary's terms and aliases, the repositories, the open tasks,
  the topics and "joseph". Names of fewer than three letters are left
  out.
  """
  def list do
    glossary = Vocabulary.glossary()

    tasks =
      [kinds: ["worker", "long-running"], order: :newest, limit: 50]
      |> Sessions.list_sessions()
      |> Enum.filter(&(&1.status in @open and is_binary(&1.name)))
      |> Enum.map(& &1.name)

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

  @doc "A name as the word list compares it."
  def plain(name) do
    name
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}]+/u, " ")
    |> String.trim()
  end
end
