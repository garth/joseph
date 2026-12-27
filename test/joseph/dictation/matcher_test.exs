defmodule Joseph.Dictation.MatcherTest do
  use ExUnit.Case, async: true

  alias Joseph.Dictation.Matcher

  @terms ~w(LiveView Fable nixos-rebuild Glühwein jalapeños beetroot HIIT Vulkan Radeon tailnet Domino's composer)

  defp sure(raw), do: raw |> Matcher.correct(@terms) |> Enum.map(&{&1.from, &1.to})

  defp doubtful(raw),
    do: raw |> Matcher.candidates(@terms) |> elem(1) |> Enum.map(&{&1.from, &1.to})

  test "the same letters, spaced or accented differently, are sure" do
    assert sure("check the live view page") == [{"live view", "LiveView"}]
    assert sure("on the tail net") == [{"tail net", "tailnet"}]
    assert sure("pizza with jalapenos") == [{"jalapenos", "jalapeños"}]
  end

  test "close spelling and sound are sure, but not for a common word or across 'a' and 'to'" do
    assert sure("add Gluhwei to the list") == [{"Gluhwei", "Glühwein"}]
    assert sure("a beat root salad") == [{"beat root", "beetroot"}]
    assert sure("I had a fable") == []
  end

  test "capitals alone, and common words that sound alike, are only doubtful" do
    assert sure("the fable model") == []
    assert {"fable", "Fable"} in doubtful("the fable model")
    assert {"vulcan", "Vulkan"} in doubtful("does vulcan see the GPU")
    assert {"hit", "HIIT"} in doubtful("a hit workout")
  end

  test "a term already right is left alone" do
    assert sure("LiveView and Fable") == []
    assert doubtful("LiveView and Fable") == []
  end

  # Review of PR #272, finding 2: an unsure term was taken out of the list
  # the sure pass reads, and its own word with it, which the list protects.
  test "a word that is an unsure term as it stands is not changed into a term like it" do
    terms = ~w(Postgres QuickBooks Postgrest QuickBook)
    unsure = ~w(Postgrest QuickBook)

    assert Matcher.candidates("restart Postgrest now", terms, unsure) == {[], []}
    assert Matcher.candidates("ask QuickBook about it", terms, unsure) == {[], []}

    # The misheard word is still corrected to the term somebody chose.
    assert {[%{from: "Postgras", to: "Postgres"}], _} =
             Matcher.candidates("restart Postgras now", terms, unsure)
  end

  # Second review of PR #272, finding 4: that rule also dropped a change
  # that keeps the letters, when a task or a file had the misheard form.
  test "an unsure term that differs only in spacing or an accent is still corrected" do
    terms = ["LiveView", "tailnet", "Glühwein", "live view", "tail net", "Gluhwein"]
    unsure = ["live view", "tail net", "Gluhwein"]

    assert {[%{from: "live view", to: "LiveView"}], []} =
             Matcher.candidates("open the live view page", terms, unsure)

    assert {[%{from: "tail net", to: "tailnet"}], []} =
             Matcher.candidates("on the tail net today", terms, unsure)

    assert {[%{from: "Gluhwein", to: "Glühwein"}], []} =
             Matcher.candidates("add Gluhwein to the list", terms, unsure)
  end
end
