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
               ~s({"api_key": "[redacted]", "name": "x"})

      assert Transcript.redact("password: hunter2") == "password: [redacted]"

      # The value after `=>`, `:=` or `==`, not only after `=` or `:`.
      assert Transcript.redact(~s(:password => "hunter2", :user => "bob")) ==
               ~s(:password => [redacted], :user => "bob")

      assert Transcript.redact(~s(password := "hunter2")) == "password := [redacted]"

      assert Transcript.redact(~s(if password == "hunter2" then)) ==
               "if password == [redacted] then"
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

    test "takes out the whole of a quoted value with escaped quotes inside, at any depth" do
      text = ~S(password = "abc\"def ghi" and done)
      assert Transcript.redact(text) == "password = [redacted] and done"

      # The same text in a report, and in a report sent on in another.
      once = Jason.encode!(%{outcome: text})
      twice = Jason.encode!(%{body: once})

      for encoded <- [once, twice, "log: " <> once, "log: " <> twice] do
        redacted = Transcript.redact(encoded)
        refute redacted =~ "def", encoded
        refute redacted =~ "ghi", encoded
        assert redacted =~ "and done", encoded
      end
    end

    test "takes out a value quoted with JSON's \\u0022, many words and all" do
      # A quote as JSON may write it, `\u0022`.
      q = "\\" <> "u0022"

      assert Transcript.redact("password=#{q}correct horse battery#{q} end") ==
               "password=[redacted] end"

      assert Transcript.redact("{#{q}password#{q}:#{q}correct horse#{q}, #{q}x#{q}: 1}") ==
               "{#{q}password#{q}:[redacted], #{q}x#{q}: 1}"

      # As a whole document it is decoded first.
      assert Transcript.redact(~s({"password": "correct#{"\\"}u0020horse"})) ==
               ~s({"password": "[redacted]"})
    end

    test "takes out a value in single quotes up to the quote that ends it" do
      assert Transcript.redact("password='don't tell' ok") == "password=[redacted] ok"

      assert Transcript.redact("password: 'abc', and the user's name") ==
               "password: [redacted], and the user's name"
    end

    test "takes out every credential of a header whose scheme has parameters" do
      digest =
        ~s(Authorization: Digest username="bob", realm="x", nonce="abc", response="6629fae49393")

      assert Transcript.redact(digest) == "Authorization: Digest [redacted]"

      aws =
        "Authorization: AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/iam, " <>
          "SignedHeaders=content-type;host, Signature=5d672d79c15b13162d9279b0855cfba6"

      assert Transcript.redact(aws) == "Authorization: AWS4-HMAC-SHA256 [redacted]"

      assert Transcript.redact(
               ~s(curl -H "Authorization: Digest username=\\"bob\\", response=\\"xyz\\"" https://x)
             ) ==
               ~s(curl -H "Authorization: Digest [redacted]" https://x)

      assert Transcript.redact("Authorization: SharedKey acct:ctzMq410TV3wS7upTBcun=") ==
               "Authorization: SharedKey [redacted]"

      for encoded <- [
            Jason.encode!(%{outcome: digest}),
            Jason.encode!(%{a: Jason.encode!(%{b: digest})})
          ] do
        refute Transcript.redact(encoded) =~ "6629fae49393"
      end
    end

    test "finds a token by its shape right after JSON's escaped newline" do
      github = "ghp_" <> String.duplicate("a1B2", 9)

      assert Transcript.redact(~S(log\n) <> github <> " end") == ~S(log\n[redacted] end)
      assert Transcript.redact(~S(log\nAKIAIOSFODNN7EXAMPLE end)) == ~S(log\n[redacted] end)
    end

    test "leaves what follows a value on the next line, escaped or not" do
      assert Transcript.redact(~S(x DB_KEY=placeholder\nBuild succeeded)) ==
               ~S(x DB_KEY=[redacted]\nBuild succeeded)

      assert Transcript.redact(~S(x Authorization: Bearer abc\nBuild succeeded)) ==
               ~S(x Authorization: Bearer [redacted]\nBuild succeeded)

      report = Jason.encode!(%{outcome: "DB_KEY=placeholder\nBuild succeeded"}, pretty: true)
      assert Transcript.redact(report) =~ ~S(DB_KEY=[redacted]\nBuild succeeded)

      assert Transcript.redact(~S({\"note\": \"Authorization: Bearer abc\", \"ok\": true})) ==
               ~S({\"note\": \"Authorization: Bearer [redacted]\", \"ok\": true})
    end

    test "leaves a document as it was printed, but for what it took out" do
      clean = Jason.encode!(%{type: "task_completed", outcome: "All done"}, pretty: true)
      assert Transcript.redact(clean) == clean

      report = Jason.encode!(%{type: "task_completed", outcome: "GH_TOKEN=abc123"}, pretty: true)
      assert Transcript.redact(report) == String.replace(report, "abc123", "[redacted]")

      assert Transcript.redact(~s({"token": 12345, "user": {"password": ["a", "b"]}})) ==
               ~s({"token": "[redacted]", "user": {"password": "[redacted]"}})

      assert Transcript.redact(~s({"Authorization": "Bearer abc", "x": "$TOKEN"})) ==
               ~s({"Authorization": "Bearer [redacted]", "x": "$TOKEN"})
    end

    test "takes out the whole of what a secret's name holds, member names included" do
      github = "ghp_" <> String.duplicate("a1B2", 9)

      for text <- [
            ~s({"token": {"#{github}": true}}),
            ~s({"password": {"hunter2": "x"}}),
            ~s({"auth": {"secret": [{"hunter2": 1}]}})
          ] do
        redacted = Transcript.redact(text)
        refute redacted =~ github, text
        refute redacted =~ "hunter2", text
      end

      assert Transcript.redact(~s({"token": {"#{github}": true}, "n": 1})) ==
               ~s({"token": "[redacted]", "n": 1})

      # Nothing to take out stays as it is.
      assert Transcript.redact(~s({"token": {}, "password": [], "secret": null})) ==
               ~s({"token": {}, "password": [], "secret": null})
    end

    test "takes out a secret whose name is in the field beside it" do
      assert Transcript.redact(~s(["password", "hunter2", "user", "bob"])) ==
               ~s(["password", "[redacted]", "user", "bob"])

      assert Transcript.redact(~s({"headers": [["Authorization", "Basic dXNlcjpwYXNz"]]})) ==
               ~s({"headers": [["Authorization", "Basic [redacted]"]]})

      env =
        ~s({"env": [{"name": "DB_PASSWORD", "value": "hunter2"}, {"name": "PORT", "value": "80"}]})

      assert Transcript.redact(env) ==
               ~s({"env": [{"name": "DB_PASSWORD", "value": "[redacted]"}, {"name": "PORT", "value": "80"}]})

      refute Transcript.redact("log " <> env) =~ "hunter2"
    end

    test "takes out a value that begins with $: a password or a hash, not only a reference" do
      for value <- [
            "$2b$12$R9h/cIPz0gi.URNNX3kh2O",
            "$argon2id$v=19$m=65536$c2FsdA",
            "$6$salt$hash",
            "$ecret"
          ] do
        for text <- [
              ~s({"password": "#{value}"}),
              "password=#{value} ok",
              ~s(password: "#{value}"),
              "Authorization: Bearer #{value}"
            ] do
          refute Transcript.redact(text) =~ value, text
        end
      end
    end

    test "takes out a JSON fragment's secrets, with text before or after it" do
      fragment = ~s({"password": ["alpha", "beta"], "user": "bob"})

      for text <- [
            "log: " <> fragment,
            fragment <> " -- sent",
            "Sent " <> fragment <> " to the server",
            Jason.encode!(%{outcome: "Sent #{fragment} to the server"}),
            Jason.encode!(%{a: Jason.encode!(%{outcome: "log: " <> fragment})})
          ] do
        redacted = Transcript.redact(text)
        refute redacted =~ "alpha", text
        refute redacted =~ "beta", text
        assert redacted =~ "bob", text
      end

      assert Transcript.redact("log: " <> fragment <> " -- sent") ==
               ~s(log: {"password": "[redacted]", "user": "bob"} -- sent)

      # A number at the end of a fragment leaves its brace and what follows.
      assert Transcript.redact(~s(note {"token": 1234} and more)) ==
               ~s(note {"token": "[redacted]"} and more)

      # A secret's value that is an array in prose goes whole.
      assert Transcript.redact(~s(password = ["alpha", "beta"] then)) ==
               "password = [redacted] then"
    end

    test "takes out a structure it cannot read to the end of its line" do
      # Escaped JSON is no fragment, so where its array ends is not known.
      text = ~S(log {\"password\": [\"alpha\", \"beta\"]} end) <> "\nnext line"
      redacted = Transcript.redact(text)
      refute redacted =~ "alpha"
      refute redacted =~ "beta"
      assert redacted =~ "next line"

      assert Transcript.redact("password: [alpha, beta]\nnext") == "password: [redacted]\nnext"
    end

    test "takes out a quoted value that runs over lines, or never closes" do
      assert Transcript.redact(~s(password = "first line\nsecond line" done)) ==
               "password = [redacted] done"

      report = Jason.encode!(%{outcome: ~s(password = "first line\nsecond line" done)})
      refute Transcript.redact(report) =~ "second line"

      assert Transcript.redact(~s(password = 'first\nsecond' ok)) == "password = [redacted] ok"
      assert Transcript.redact(~s(password = "never closed\nat all)) == "password = [redacted]"
    end

    test "takes out a YAML block under a secret's name" do
      assert Transcript.redact("db:\n  password: |\n    first\n    second\n  port: 5432") ==
               "db:\n  password: [redacted]\n  port: 5432"

      assert Transcript.redact("password:\n  hunter2\nport: 1") == "password:[redacted]\nport: 1"

      # A name with nothing after it and nothing under it has nothing to take.
      assert Transcript.redact("PASSWORD=\nPORT=4000") == "PASSWORD=\nPORT=4000"
      assert Transcript.redact("password:\nport: 1") == "password:\nport: 1"
    end

    test "takes out the rest of the line after a colon or a spaced equals sign" do
      assert Transcript.redact("the wifi password: correct horse battery staple\nnext") ==
               "the wifi password: [redacted]\nnext"

      assert Transcript.redact("password = correct horse battery") == "password = [redacted]"

      # As far as the quote that ends a JSON string, or its escaped newline.
      assert Transcript.redact(~s(log "note": "password: abc def", "x": 1)) ==
               ~s(log "note": "password: [redacted]", "x": 1)

      assert Transcript.redact(~S(log password: abc def\nnext)) ==
               ~S(log password: [redacted]\nnext)

      # A bare `=`, as a shell or an address writes it, ends at white space.
      assert Transcript.redact("GH_TOKEN=abc make test") == "GH_TOKEN=[redacted] make test"

      assert Transcript.redact("https://x.test/?token=abc&page=2") ==
               "https://x.test/?token=[redacted]&page=2"
    end

    test "takes out a Digest header's parameters on the lines that carry it on" do
      header = ~s(Authorization: Digest username="bob",\n response="6629fae49393", nc=1\nnext)
      assert Transcript.redact(header) == "Authorization: Digest [redacted]\nnext"
      refute Transcript.redact(Jason.encode!(%{outcome: header})) =~ "6629fae49393"
    end

    test "takes out what runs on from a quoted value with no break" do
      # Six backslashes close the quote, and the word after it is part of
      # the value, as a shell would read it.
      assert Transcript.redact(~S(token="\\\\\\"abc123" end)) == ~S(token=[redacted]" end)
      assert Transcript.redact(~s(password="abc"def ok)) == "password=[redacted] ok"
      assert Transcript.redact(~s(password: "abc", next)) == "password: [redacted], next"
    end

    test "takes out the next line when a secret's name ends its line" do
      assert Transcript.redact("Login\npassword:\nhunter2\nThanks") ==
               "Login\npassword:[redacted]\nThanks"

      assert Transcript.redact("API_KEY=\n\n  YWJjZA==\nnext") == "API_KEY=[redacted]\nnext"
    end

    test "takes out a private key whose END line is missing" do
      text = "before\n-----BEGIN RSA PRIVATE KEY-----\nMIIEow\nIBAAKC"
      assert Transcript.redact(text) == "before\n[private key redacted]"
    end

    test "changes a JSON document in place, numbers and spacing kept" do
      text = ~s({"token": "x", "n": 1.0000000000000001, "big": 1e400})

      assert Transcript.redact(text) ==
               ~s({"token": "[redacted]", "n": 1.0000000000000001, "big": 1e400})

      pretty = ~s({\n  "a": [\n    1.50,\n    {"password": "x"}\n  ]\n}\n)
      assert Transcript.redact(pretty) == String.replace(pretty, ~s("x"), ~s("[redacted]"))
    end

    test "grows a deep document by no more than what it puts in" do
      for depth <- [32, 600] do
        text =
          String.duplicate("[", depth) <>
            ~s({"token": "x"}) <> String.duplicate("]", depth) <> "\n"

        redacted = Transcript.redact(text)
        refute redacted =~ ~s("x")
        assert byte_size(redacted) <= byte_size(text) + byte_size("[redacted]")
      end
    end

    test "reads a text of brackets that never close in one pass" do
      text = String.duplicate("[{", 50_000) <> ~s("password": "hunter2")
      {micros, redacted} = :timer.tc(fn -> Transcript.redact(text) end)
      refute redacted =~ "hunter2"
      assert micros < 2_000_000
    end

    test "takes out the credential of an Authorization header" do
      assert Transcript.redact("Authorization: Bearer abc.def-123") ==
               "Authorization: Bearer [redacted]"

      assert Transcript.redact(~s(curl -H "authorization: token abc123" https://x.test)) ==
               ~s(curl -H "authorization: token [redacted]" https://x.test)

      assert Transcript.redact(~s("Authorization": "Basic dXNlcjpwYXNz")) ==
               ~s("Authorization": "Basic [redacted]")

      assert Transcript.redact("Authorization: abc123") == "Authorization: [redacted]"

      assert Transcript.redact("PROXY_AUTHORIZATION: Basic dXNlcjpwYXNz") ==
               "PROXY_AUTHORIZATION: Basic [redacted]"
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

    test "takes out a reference to a secret as it would the secret" do
      assert Transcript.redact(~s|curl -H "Authorization: token $(gh auth token)"|) ==
               ~s|curl -H "Authorization: token [redacted]"|

      assert Transcript.redact("GH_TOKEN=$OTHER make") == "GH_TOKEN=[redacted] make"
    end

    test "leaves ordinary text alone" do
      for text <- [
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
