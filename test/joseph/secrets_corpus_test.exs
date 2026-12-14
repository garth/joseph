defmodule Joseph.SecretsCorpusTest do
  # The corpus in test/support/fixtures/secrets: shapes a secret is
  # written in that must be masked, and ordinary text with the words that
  # mark a secret that must come through as it is.
  use ExUnit.Case, async: true

  alias Joseph.Secrets
  alias Joseph.Secrets.Json

  @dir "test/support/fixtures/secrets"

  for file <- ~w(leaks.txt ordinary.txt), do: @external_resource(Path.join(@dir, file))

  defp cases(file) do
    @dir
    |> Path.join(file)
    |> File.read!()
    |> String.split("\n")
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
  end

  # `\u{XXXX}` is that character and `\n` a line break.
  defp decode(line) do
    line = String.replace(line, "\\n", "\n")

    Regex.replace(~r/\\u\{([0-9A-Fa-f]+)\}/, line, fn _all, hex ->
      <<String.to_integer(hex, 16)::utf8>>
    end)
  end

  defp mask(text) do
    {:ok, masked} = Secrets.mask(text)
    masked
  end

  describe "every shape in the corpus of leaks" do
    test "is masked as written, in a report's JSON once and twice, and in prose" do
      cases = cases("leaks.txt")
      assert length(cases) > 50

      for line <- cases do
        {alone?, line} =
          case line do
            "[alone]" <> rest -> {true, rest}
            rest -> {false, rest}
          end

        marked = decode(line)
        secrets = for [_all, secret] <- Regex.scan(~r/«(.*?)»/s, marked), do: secret
        assert secrets != [], "no secret is marked in #{inspect(line)}"

        text = String.replace(marked, ["«", "»"], "")
        once = Jason.encode!(%{outcome: text})
        twice = Jason.encode!(%{body: once})

        shapes =
          if alone?,
            do: [text, once, twice],
            else: [text, once, twice, "log: " <> once, "log: " <> twice, "Sent " <> text <> " on"]

        for shape <- shapes, secret <- secrets do
          refute mask(shape) =~ secret, "#{inspect(secret)} came through in #{inspect(shape)}"
        end

        # What comes before the secret stays, unless a JSON document was
        # printed again.
        [before | _] = String.split(marked, "«")

        unless Json.document?(text),
          do: assert(String.starts_with?(mask(text), before), inspect(text))
      end
    end
  end

  describe "the corpus of ordinary text" do
    test "comes through unchanged, as written and in a report's JSON" do
      cases = cases("ordinary.txt")
      assert length(cases) >= 80

      changed =
        for line <- cases,
            text = decode(line),
            json = Jason.encode!(%{outcome: text}),
            mask(text) != text or mask(json) != json,
            do: {text, mask(text)}

      assert changed == [], "false alarms: #{inspect(changed, pretty: true)}"
    end
  end
end
