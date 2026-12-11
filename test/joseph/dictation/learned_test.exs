defmodule Joseph.Dictation.LearnedTest do
  use Joseph.DataCase, async: false

  alias Joseph.Dictation.{Learned, Vocabulary}
  alias Joseph.Vault

  setup do
    dir = Vault.dir(:dictation)
    File.write!(Path.join(dir, "glossary.md"), "- Glühwein\n- khal\n")

    on_exit(fn ->
      for file <- ~w(glossary.md learned.md rejected.md), do: File.rm(Path.join(dir, file))
    end)

    %{dir: dir}
  end

  test "a retyped term is learned as what it was misheard as", %{dir: dir} do
    assert :ok = Learned.learn("Blue Queen", "glühwein")
    assert :ok = Learned.learn("glue  vine", "Glühwein")
    assert :ok = Learned.learn("blue queen", "Glühwein")
    assert :ok = Learned.learn("cowl", "khal")

    assert Learned.aliases() == [
             %{term: "Glühwein", aliases: ["Blue Queen", "glue vine"]},
             %{term: "khal", aliases: ["cowl"]}
           ]

    assert File.read!(Path.join(dir, "learned.md")) =~ "# Learned by dictation"
    assert {"Blue Queen", "Glühwein"} in Vocabulary.aliases()
  end

  test "only a term of the vocabulary is learned, from a few words" do
    assert {:error, :not_a_term} = Learned.learn("blue cheese", "Roquefort")
    assert {:error, :invalid} = Learned.learn("one two three four five", "khal")
    assert {:error, :invalid} = Learned.learn("Khal", "khal")
    assert Learned.aliases() == []
  end

  test "an undone correction is remembered" do
    assert :ok = Learned.reject("dominoes", "LiveView")
    assert MapSet.member?(Learned.rejected(), {"dominoes", "LiveView"})
  end
end
