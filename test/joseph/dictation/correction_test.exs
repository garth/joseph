defmodule Joseph.Dictation.CorrectionTest do
  use Joseph.DataCase, async: false

  import Joseph.DictationHelpers

  alias Joseph.Dictation.Correction

  @terms ~w(LiveView Fable Glühwein HIIT Vulkan Domino's)

  setup do
    enable_dictation(llm_url: "http://llm.test", correction: "local")
    :persistent_term.erase({Joseph.Dictation, :restarted, :llm})

    %{
      context: %{
        terms: @terms,
        aliases: [],
        rejected: MapSet.new(),
        recent: ["Is Fable used for tasks?"]
      }
    }
  end

  # The model answers `answers`, and the test is sent each request's body.
  defp model_says(answers) do
    test = self()

    Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:model, JSON.decode!(body)})
      content = JSON.encode!(%{answers: answers})
      Req.Test.json(conn, %{choices: [%{message: %{content: content}}]})
    end)
  end

  test "sure fixes go in at once, and the model says yes or no to the doubtful ones", %{
    context: context
  } do
    model_says([true, false])
    result = Correction.correct("check the live view page and the fable model, a hit", context)

    assert result.text == "check the LiveView page and the Fable model, a hit"
    assert result.checked

    assert result.changes == [
             %{from: "live view", to: "LiveView", at: 10, by: "matcher"},
             %{from: "fable", to: "Fable", at: 32, by: "model"}
           ]

    assert_received {:model, body}
    assert body["chat_template_kwargs"] == %{"enable_thinking" => false}
    [_system, %{"content" => user}] = body["messages"]
    assert user =~ ~s(1. "fable" -> "Fable")
    assert user =~ "Is Fable used for tasks?"

    assert get_in(body, [
             "response_format",
             "json_schema",
             "schema",
             "properties",
             "answers",
             "maxItems"
           ]) == 2
  end

  test "no model is asked when nothing is doubtful", %{context: context} do
    model_says([])

    assert %{text: "the LiveView page", checked: false} =
             Correction.correct("the live view page", context)

    refute_received {:model, _}
  end

  test "an answer of the wrong shape is no answer, and the sure fixes stand", %{context: context} do
    model_says([true, true, true])
    result = Correction.correct("the live view page and the fable model", context)
    assert result.text == "the LiveView page and the fable model"
    refute result.checked
  end

  @tag :capture_log
  test "NaN from the GPU asks for a restart, once in two minutes", %{context: context} do
    file = Path.join(System.tmp_dir!(), "llm-restart-#{System.unique_integer([:positive])}")
    enable_dictation(llm_url: "http://llm.test", correction: "local", llm_restart_file: file)

    Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
      conn
      |> Plug.Conn.put_status(500)
      |> Req.Test.json(%{
        error: %{
          code: 500,
          message: "got exception: Unexpected empty grammar stack after accepting piece: G (38)"
        }
      })
    end)

    result = Correction.correct("the live view page and the fable model", context)
    assert result.text == "the LiveView page and the fable model"
    assert File.exists?(file)

    File.rm!(file)
    Correction.correct("the fable model", context)
    refute File.exists?(file)
  end

  test "misheard forms are put right first, and undone corrections are not made again", %{
    context: context
  } do
    model_says([true])

    context = %{
      context
      | aliases: [{"Blue Queen", "Glühwein"}],
        rejected: MapSet.new([{"live view", "LiveView"}])
    }

    result = Correction.correct("add blue queen and the live view page", context)
    assert result.text == "add Glühwein and the live view page"
    assert [%{from: "blue queen", to: "Glühwein", by: "alias"}] = result.changes
  end

  test "the matcher backend never asks the model, and off changes nothing", %{context: context} do
    model_says([true])
    enable_dictation(llm_url: "http://llm.test", correction: "matcher")

    assert %{text: "the LiveView page and the fable model"} =
             Correction.correct("the live view page and the fable model", context)

    refute_received {:model, _}

    enable_dictation(correction: "local", llm_url: nil)

    assert %{text: "the live view page", changes: []} =
             Correction.correct("the live view page", context)
  end

  test "places are counted in UTF-16, as the browser counts" do
    {text, changes} =
      Correction.apply_changes("😀 Glühwein and live view", [
        %{from: "live view", to: "LiveView", by: "matcher"}
      ])

    assert text == "😀 Glühwein and LiveView"
    assert [%{at: 16}] = changes
    assert String.slice(text, 15, 8) == "LiveView"
  end
end
