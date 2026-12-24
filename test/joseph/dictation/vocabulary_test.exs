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

  # First review of PR #241, L7: the glossary's terms went to the models
  # with no check for secrets.
  test "an entry with a secret in it is left out of the terms", %{path: path} do
    File.write!(
      path,
      "- vdirsyncer\n- ghp_R8x2Kq9LmZ4vTn7Wp3Ys6Bd1Hf5Jc0Ga2UeQ\n- deploy: password: hunter2\n"
    )

    assert [%{term: "vdirsyncer"}] = Vocabulary.glossary()
    terms = Vocabulary.terms() ++ Vocabulary.match_terms()
    assert "vdirsyncer" in terms
    refute Enum.any?(terms, &(&1 =~ "ghp_" or &1 =~ "deploy"))
    assert Vocabulary.aliases() == []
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

  describe "a session's workspace" do
    setup do
      root = Path.join(System.tmp_dir!(), "vocab-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      dir = Vault.dir(:dictation)
      File.mkdir_p!(Path.join(dir, "workspaces"))
      glossary = Path.join([dir, "workspaces", "acme.md"])
      on_exit(fn -> File.rm(glossary) end)

      workspace =
        Joseph.Repo.insert!(%Joseph.Workspaces.Workspace{
          type: "repo",
          repo: "acme",
          branch: "b",
          path: root
        })

      session = running_session(%{name: "Fix the thing", workspace_id: workspace.id})
      %{root: root, glossary: glossary, session: session}
    end

    test "its glossary comes first, then harvested terms, then the global glossary", %{
      path: path,
      root: root,
      glossary: glossary,
      session: session
    } do
      File.write!(path, "- Glühwein\n")
      File.write!(glossary, "- Zorblax: sore black\n")

      File.write!(
        root <> "/README.md",
        "# Acme\n\nThe QXZ engine and the QXZ queue use FooBarBaz.\n\n## Frobnicator\n"
      )

      context = %{session_id: session.id}
      terms = Vocabulary.terms(context)
      assert Enum.take(terms, 2) == ["Fix the thing", "Zorblax"]
      assert Enum.find_index(terms, &(&1 == "QXZ")) < Enum.find_index(terms, &(&1 == "Glühwein"))
      assert "FooBarBaz" in terms and "Frobnicator" in terms

      assert Vocabulary.prompt(context) =~ ~r/Zorblax, .*QXZ.*Glühwein/
      assert "Zorblax" in Vocabulary.match_terms(context)
      assert {"sore black", "Zorblax"} in Vocabulary.aliases(context)

      # Joseph's own conversation, with no workspace, is as before.
      refute "Zorblax" in Vocabulary.match_terms()
      refute {"sore black", "Zorblax"} in Vocabulary.aliases()
      refute "Zorblax" in Vocabulary.terms(%{})
    end

    test "harvesting is bounded, keeps real terms and skips common words", %{
      root: root,
      session: session
    } do
      shouting = Enum.map_join(1..40, " ", &"WORD#{&1}X")

      File.write!(
        root <> "/CLAUDE.md",
        "# Notes\n\nREADME TODO NOTE once ONCE. #{shouting}\n\n## Overview\n"
      )

      File.write!(root <> "/AGENTS.md", "ABC ABC ABC\n")
      terms = Vocabulary.harvest(%{session_id: session.id})
      assert length(terms) <= 12
      assert "ABC" in terms
      refute "README" in terms
      refute "ONCE" in terms
      refute "Overview" in terms
    end

    test "a changed file is harvested again", %{root: root, session: session} do
      File.write!(root <> "/README.md", "QQQ QQQ\n")
      assert Vocabulary.harvest(%{session_id: session.id}) == ["QQQ"]
      File.write!(root <> "/README.md", "ZZZ ZZZ and more\n")
      assert Vocabulary.harvest(%{session_id: session.id}) == ["ZZZ"]
    end
  end

  test "open task names are match terms, without the identifier-like ones" do
    running_session(%{name: "Android push-to-talk"})
    running_session(%{name: "fix_login_flow"})
    terms = Vocabulary.match_terms()
    assert "Android push-to-talk" in terms
    refute "fix_login_flow" in terms
  end

  # Review of PR #172, finding 11: a task name with a password in plain
  # words passed the identifier filter and went to the models.
  test "a task name that holds a secret goes to no model" do
    looked_at = create_session(%{name: "Mail login password: hunter"})
    running_session(%{name: "Router admin pwd: swordfish"})
    running_session(%{name: "Android push-to-talk"})

    context = %{session_id: looked_at.id}
    prompt = Vocabulary.prompt(context)
    terms = Vocabulary.terms(context) ++ Vocabulary.match_terms(context)

    assert prompt =~ "Android push-to-talk"
    assert "Android push-to-talk" in terms

    for text <- [prompt | terms] do
      refute text =~ "hunter"
      refute text =~ "swordfish"
    end
  end
end
