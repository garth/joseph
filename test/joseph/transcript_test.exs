defmodule Joseph.TranscriptTest do
  use ExUnit.Case, async: true

  alias Joseph.Transcript

  defp window(count, opts) do
    1..count//1
    |> Enum.reduce(Transcript.new(opts), fn n, window ->
      Transcript.add(window, %{kind: "said", text: "entry #{n}"})
    end)
    |> Transcript.finish()
  end

  defp numbers(result), do: Enum.map(result.entries, & &1.n)

  describe "the window" do
    test "keeps the most recent entries, numbered from 1" do
      result = window(50, limit: 5)

      assert numbers(result) == [46, 47, 48, 49, 50]
      assert Enum.map(result.entries, & &1.text) |> List.last() == "entry 50"
      assert result.total == 50
      assert result.earlier
    end

    test "defaults to 20 entries" do
      assert numbers(window(50, [])) == Enum.to_list(31..50)
    end

    test "says there is nothing earlier when the whole log fits" do
      result = window(3, limit: 5)

      assert numbers(result) == [1, 2, 3]
      refute result.earlier
    end

    test "pages back with before" do
      result = window(50, limit: 5, before: 46)

      assert numbers(result) == [41, 42, 43, 44, 45]
      assert result.earlier

      first = window(50, limit: 5, before: 4)
      assert numbers(first) == [1, 2, 3]
      refute first.earlier
    end

    test "gives what is new with after" do
      assert numbers(window(50, after: 47)) == [48, 49, 50]
      assert window(50, after: 50).entries == []
      refute window(50, after: 47).earlier
    end

    test "keeps the latest of what is new when it does not all fit" do
      result = window(50, after: 10, limit: 3)

      assert numbers(result) == [48, 49, 50]
      assert result.earlier
    end

    test "gives one entry alone between after and before" do
      assert numbers(window(50, after: 6, before: 8)) == [7]
    end

    test "never keeps more than 100 entries, and keeps none when asked for none" do
      assert length(window(300, limit: 5_000).entries) == 100

      none = window(10, limit: 0)
      assert none.entries == []
      assert none.total == 10
      assert none.earlier
    end

    test "falls back to the defaults for values that are not numbers in range" do
      assert numbers(window(30, limit: -1, after: "x", before: -3)) == Enum.to_list(11..30)
    end

    test "tells an adapter the number the next entry will get" do
      window = Transcript.new()
      assert Transcript.next(window) == 1
      assert window |> Transcript.add(%{kind: "said", text: "a"}) |> Transcript.next() == 2
    end
  end

  describe "present/2" do
    test "leaves a short entry as it is" do
      assert [%{n: 1, text: "short"} = entry] = Transcript.present([%{n: 1, text: "short"}])
      refute Map.has_key?(entry, :truncated)
    end

    test "keeps both ends of a long entry and says how much is left out" do
      text = String.duplicate("a", 3_000) <> String.duplicate("z", 3_000)

      assert [%{truncated: true, chars: 6_000, text: short}] =
               Transcript.present([%{n: 1, text: text}])

      assert String.starts_with?(short, "aaa")
      assert String.ends_with?(short, "zzz")
      assert short =~ "[… 5000 of 6000 characters left out …]"
      assert String.length(short) < 1_100
    end

    test "takes a larger limit, up to 8000 characters" do
      long = String.duplicate("a", 20_000)

      assert [%{text: text}] = Transcript.present([%{n: 1, text: long}], 5_000)
      assert String.length(text) in 5_000..5_100

      assert [%{text: text}] = Transcript.present([%{n: 1, text: long}], 1_000_000)
      assert String.length(text) in 8_000..8_100
    end

    test "counts characters, not bytes" do
      text = String.duplicate("é", 2_000)
      assert [%{chars: 2_000, text: short}] = Transcript.present([%{n: 1, text: text}])
      assert String.valid?(short)
    end

    test "redacts before it shortens" do
      text = "GH_TOKEN=" <> String.duplicate("s", 5_000)
      assert [%{text: "GH_TOKEN=[redacted]"}] = Transcript.present([%{n: 1, text: text}])
    end
  end

  describe "redact/1" do
    test "takes out the value of a variable named as a token, key, secret or password" do
      assert Transcript.redact("GH_TOKEN=ghx123 make") == "GH_TOKEN=[redacted] make"

      assert Transcript.redact("export AWS_SECRET_ACCESS_KEY='abc def'") ==
               "export AWS_SECRET_ACCESS_KEY=[redacted]"

      assert Transcript.redact("CLIENT_SECRET: \"s3cr3t\"") == "CLIENT_SECRET: [redacted]"

      assert Transcript.redact("DB_PASSWORD=hunter2\nPORT=4000") ==
               "DB_PASSWORD=[redacted]\nPORT=4000"

      assert Transcript.redact(~s({"api_key": "abc123", "name": "x"})) ==
               ~s({"api_key": [redacted], "name": "x"})

      assert Transcript.redact("password: hunter2") == "password: [redacted]"
    end

    test "takes out a quoted value whose quotes JSON escaped, once or more" do
      text =
        ~s(password = "hunter2 xyz", {"api_key": "abc123"}, Authorization: "Basic dXNlcjpwYXNz",\nAWS_KEY=s3cr3t)

      once = Jason.encode!(%{outcome: text})
      twice = Jason.encode!(%{body: once})

      for encoded <- [once, twice] do
        redacted = Transcript.redact(encoded)

        for secret <- ["hunter2", "xyz", "abc123", "dXNlcjpwYXNz", "s3cr3t"] do
          refute redacted =~ secret
        end
      end

      assert Transcript.redact(~s("password = \\"hunter2 xyz\\" and more")) ==
               ~s("password = [redacted] and more")

      assert Transcript.redact(~s("line\\nDB_KEY=abc")) == ~s("line\\nDB_KEY=[redacted]")
    end

    test "takes out the credential of an Authorization header" do
      assert Transcript.redact("Authorization: Bearer abc.def-123") ==
               "Authorization: Bearer [redacted]"

      assert Transcript.redact(~s(curl -H "authorization: token abc123" https://x.test)) ==
               ~s(curl -H "authorization: token [redacted]" https://x.test)

      assert Transcript.redact(~s("Authorization": "Basic dXNlcjpwYXNz")) ==
               ~s("Authorization": "Basic [redacted]")

      assert Transcript.redact("Authorization: abc123") == "Authorization: [redacted]"
    end

    test "takes out the password in an address" do
      assert Transcript.redact("postgres://app:hunter2@db.test/app") ==
               "postgres://app:[redacted]@db.test/app"
    end

    test "takes out tokens it knows by their shape, and private keys" do
      github = "ghp_" <> String.duplicate("a1B2", 9)
      assert Transcript.redact("pushed with #{github} today") == "pushed with [redacted] today"

      assert Transcript.redact("key id AKIAIOSFODNN7EXAMPLE") == "key id [redacted]"

      pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaA==\n-----END OPENSSH PRIVATE KEY-----"
      assert Transcript.redact("before\n#{pem}\nafter") == "before\n[private key redacted]\nafter"
    end

    test "leaves a reference to a secret, and ordinary text, alone" do
      for text <- [
            ~s|curl -H "Authorization: token $(gh auth token)"|,
            "GH_TOKEN=$OTHER make",
            "Token scopes: 'gist', 'repo'",
            "the key to this is patience",
            ~s({"key": "value", "tokens": 512}),
            "see https://example.test/a:b for more"
          ] do
        assert Transcript.redact(text) == text
      end
    end
  end
end
