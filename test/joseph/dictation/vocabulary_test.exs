defmodule Joseph.Dictation.VocabularyTest do
  use Joseph.DataCase, async: false

  import Joseph.SessionHelpers

  alias Joseph.Dictation.Vocabulary
  alias Joseph.Vault

  setup do
    path = Path.join(Vault.dir(:dictation), "glossary.md")
    on_exit(fn -> File.rm(path) end)
    %{path: path}
  end

  test "reads list items as terms, with what they are misheard as after a colon" do
    text = """
    # Dictation glossary

    Words Whisper should expect. This line is not a term.

    - LiveView
    * Glühwein: Blue Queen, glue vine
      - khal: cowl
    - : nothing
    """

    assert Vocabulary.parse(text) == [
             %{term: "LiveView", aliases: []},
             %{term: "Glühwein", aliases: ["Blue Queen", "glue vine"]},
             %{term: "khal", aliases: ["cowl"]}
           ]
  end

  test "a missing glossary is an empty one" do
    assert Vocabulary.glossary() == []
  end

  test "the prompt names the task in view first, then the glossary, the open tasks and Joseph's names",
       %{path: path} do
    File.write!(path, "- Glühwein: Blue Queen\n- vdirsyncer\n")
    looked_at = create_session(%{name: "Fitness weekly report"})
    running_session(%{name: "Android app: push-to-talk"})
    done = running_session(%{name: "Old finished work"})
    {:ok, _} = Joseph.Sessions.set_status(done.id, "failed")

    prompt = Vocabulary.prompt(%{session_id: looked_at.id})

    assert prompt =~
             ~r/^A message to Joseph about Fitness weekly report, Glühwein, vdirsyncer, .*Android app: push-to-talk.*, LiveView, .*\.$/

    refute prompt =~ "Old finished work"
    refute prompt =~ "Blue Queen"
    # Each term once, whatever its case: "Joseph" is not repeated.
    assert length(String.split(prompt, "Joseph")) == 2
  end

  test "identifiers stay out of the prompt, and a long term does not crowd out shorter ones", %{
    path: path
  } do
    File.write!(
      path,
      "- fix_login_flow\n- Dictation-file-issue-build\n- #{String.duplicate("x", 390)}\n- vdirsyncer\n"
    )

    prompt = Vocabulary.prompt()
    assert prompt =~ "vdirsyncer"
    refute prompt =~ "fix_login_flow"
    refute prompt =~ "Dictation-file-issue-build"
    refute prompt =~ "xxxx"
  end

  test "the prompt is cut to stay inside what Whisper reads", %{path: path} do
    File.write!(path, Enum.map_join(1..200, "\n", &"- term number #{&1}"))

    prompt = Vocabulary.prompt()
    assert String.length(prompt) < 420
    assert prompt =~ "term number 1,"
    assert String.ends_with?(prompt, ".")
  end
end
