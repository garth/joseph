defmodule Joseph.Dictation.PhoneticTest do
  use ExUnit.Case, async: true

  alias Joseph.Dictation.Phonetic

  # The values are those of Python's jellyfish 1.2.1, which the matcher's
  # thresholds were tuned with.
  test "Metaphone codes are jellyfish's" do
    for {word, code} <- [
          {"vulkan", "FLKN"},
          {"vulcan", "FLKN"},
          {"radeon", "RTN"},
          {"radian", "RTN"},
          {"gluhwein", "KLWN"},
          {"gluhwei", "KLW"},
          {"knight", "NT"},
          {"phoenix", "FNKS"},
          {"thumb", "0M"},
          {"khal", "KHL"},
          {"cowl", "KL"},
          {"dominoes", "TMNS"},
          {"xylophone", "SLFN"},
          {"wright", "RT"},
          {"science", "SSNS"},
          {"judge", "JJ"},
          {"laugh", "LKH"},
          {"tough", "TKH"},
          {"ghost", "KHST"},
          {"school", "SXL"},
          {"beetroot", "BTRT"},
          {"beatroot", "BTRT"}
        ] do
      assert {word, Phonetic.metaphone(word)} == {word, code}
    end
  end

  test "Jaro–Winkler and Levenshtein are jellyfish's" do
    for {a, b, jw, distance} <- [
          {"gluhwei", "gluhwein", 0.975, 1},
          {"liveview", "liveview", 1.0, 0},
          {"tailnet", "tailscale", 0.853968253968254, 5},
          {"dominoes", "dominos", 0.975, 1},
          {"martha", "marhta", 0.9611111111111111, 2}
        ] do
      assert_in_delta Phonetic.jaro_winkler(a, b), jw, 1.0e-9
      assert Phonetic.levenshtein(a, b) == distance
    end
  end

  test "squash keeps letters and digits, without accents or case" do
    assert Phonetic.squash("Glühwein!") == "gluhwein"
    assert Phonetic.squash("nixos-rebuild") == "nixosrebuild"
    assert Phonetic.squash("Domino's") == "dominos"
  end
end
