defmodule Joseph.SecretsTest do
  # The scanner touches no database, so these run alongside other tests.
  use ExUnit.Case, async: true

  alias Joseph.Secrets
  alias Joseph.Secrets.RuleSet

  # A token of `length` characters from `alphabet`, the same every run.
  defp token(
         prefix,
         length,
         alphabet \\ ~c"abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"
       ) do
    :rand.seed(:exsss, {length, byte_size(prefix), 7})
    prefix <> for(_ <- 1..length, into: "", do: <<Enum.random(alphabet)>>)
  end

  defp mask(text) do
    {:ok, masked} = Secrets.mask(text)
    masked
  end

  # `text` as it is, in a report's JSON once and twice, and inside a line
  # of prose (where a JSON document is no longer one).
  defp shapes(text) do
    once = Jason.encode!(%{outcome: text})
    twice = Jason.encode!(%{body: once})
    [text, once, twice, "log: " <> once, "log: " <> twice, "Sent " <> text <> " on"]
  end

  describe "the vendored gitleaks rules" do
    test "are the TOML they were made from" do
      json = RuleSet.gitleaks_path() |> File.read!() |> Jason.decode!()
      toml = Application.app_dir(:joseph, "priv/secrets/gitleaks.toml")

      assert json["source"]["sha256"] ==
               toml
               |> File.read!()
               |> then(&:crypto.hash(:sha256, &1))
               |> Base.encode16(case: :lower)

      assert File.exists?(Application.app_dir(:joseph, "priv/secrets/LICENSE.gitleaks"))
    end

    test "all compile, and only the ones scoped to paths are left out" do
      rules = Tuple.to_list(RuleSet.get().rules)
      gitleaks = Enum.filter(rules, &(&1.source == :gitleaks))

      assert length(gitleaks) == 217

      refute Enum.any?(
               gitleaks,
               &(&1.id in ~w(pkcs12-file kubernetes-secret-yaml nuget-config-password))
             )

      assert Enum.any?(gitleaks, &(&1.id == "generic-api-key"))
    end

    test "lose the lazy name prefix that made PCRE slow, and keep the secret it found" do
      generic = RuleSet.get().rules |> Tuple.to_list() |> Enum.find(&(&1.id == "generic-api-key"))
      assert generic.prefix == 50

      key = token("", 32)
      assert mask("my_service_api_key = #{key}") == "my_service_api_key = [redacted]"
    end

    test "find the tokens of known providers by their shape, whatever follows them" do
      # Gitleaks ends most of its patterns with a quote, white space, a
      # semicolon or the end of the text. In a message a token is as often
      # followed by a full stop, a bracket, Markdown or the rest of an
      # address, so every shape is tried, in JSON and in prose too.
      for {provider, secret} <- provider_tokens(),
          {shape, text} <- token_shapes(secret),
          text <- shapes(text) do
        masked = mask(text)
        refute masked =~ secret, "#{provider} #{shape}: #{text}"
        assert masked =~ "[redacted]", "#{provider} #{shape}: #{text}"
      end
    end

    test "keep the text round a token" do
      key = token("sk-ant-api03-", 93) <> "AA"
      assert mask("The key is #{key}.") == "The key is [redacted]."
      assert mask("Key: **#{key}**, then go") == "Key: **[redacted]**, then go"
      assert mask("the key (#{key}) works") == "the key ([redacted]) works"

      assert mask("https://api.example.com/hook/#{key}/send") ==
               "https://api.example.com/hook/[redacted]/send"
    end

    test "still need a token to end where its characters do" do
      # A token followed by more of its own characters is no token of that
      # shape, as before.
      longer = token("sk_live_", 24) <> "_and_more_words"
      assert mask("see #{longer} here") =~ "_and_more_words"
    end

    test "find a JSON Web Token" do
      jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0." <> token("", 43)
      refute mask("cookie #{jwt} sent") =~ jwt
    end

    test "honour gitleaks' allowlists: a known example, a reference, low entropy" do
      # The global stopword `abcdefghijklmnopqrstuvwxyz` allows this one,
      # as gitleaks does, but the name before it is Joseph's.
      sequence = "ghp_aBcDeFgHiJkLmNoPqRsTuVwXyZ0123456789"
      assert mask("see #{sequence}") == "see #{sequence}"
      assert mask("GH_TOKEN=#{sequence}") == "GH_TOKEN=[redacted]"

      assert mask("auth_header_name = X-Custom-Header-Value") ==
               "auth_header_name = X-Custom-Header-Value"
    end
  end

  describe "names that mark a secret" do
    test "take out the value of a variable named as a token, key, secret or password" do
      assert mask("GH_TOKEN=ghx123 make") == "GH_TOKEN=[redacted] make"

      assert mask("export AWS_SECRET_ACCESS_KEY='abc def'") ==
               "export AWS_SECRET_ACCESS_KEY='[redacted]'"

      assert mask("CLIENT_SECRET: \"s3cr3t\"") == "CLIENT_SECRET: \"[redacted]\""
      assert mask("DB_PASSWORD=hunter2\nPORT=4000") == "DB_PASSWORD=[redacted]\nPORT=4000"
      assert mask("password: hunter2") == "password: [redacted]"

      assert mask(~s(:password => "hunter2", :user => "bob")) ==
               ~s(:password => "[redacted]", :user => "bob")

      assert mask(~s(password := "hunter2")) == ~s(password := "[redacted]")
      assert mask(~s(if password == "hunter2" then)) == ~s(if password == "[redacted]" then)
    end

    test "count hyphenated, dotted and camel-cased names, and capitals ending in KEY" do
      for name <- ~w(X-SIGNING-KEY db.password apiKey x-api-key STRIPE_KEY private_key passphrase),
          text <- shapes("#{name}: s3cr3t-value") do
        refute mask(text) =~ "s3cr3t-value", text
      end
    end

    test "leave names that only begin with a secret's word, or end in another" do
      for text <- [
            "max_tokens: 4096 and tokens: 12",
            "token_url: https://example.test/token",
            "password_file: /run/secrets/db",
            "secretary: Jane",
            "Token scopes: 'gist', 'repo'",
            "the key to this is patience",
            "monkey: banana",
            "see https://example.test/a:b for more"
          ] do
        assert mask(text) == text
      end
    end

    test "take out a value quoted at any depth of JSON escaping" do
      text =
        ~s(password = "hunter2 xyz", {"api_key": "abc123"}, Authorization: "Basic dXNlcjpwYXNz",\nAWS_KEY=s3cr3t)

      for encoded <- shapes(text) do
        masked = mask(encoded)

        for secret <- ["hunter2", "xyz", "abc123", "dXNlcjpwYXNz", "s3cr3t"] do
          refute masked =~ secret, encoded
        end
      end

      assert mask(~S(password = "abc\"def ghi" and done)) == ~S(password = "[redacted]" and done)
    end

    test "take out the whole of a quoted value with escaped quotes inside, at any depth" do
      for encoded <- shapes(~S(password = "abc\"def ghi" and done)) do
        masked = mask(encoded)
        refute masked =~ "def", encoded
        refute masked =~ "ghi", encoded
        assert masked =~ "and done", encoded
      end
    end

    test "take out a value quoted with JSON's \\u0022, many words and all" do
      q = "\\" <> "u0022"

      assert mask("password=#{q}correct horse battery#{q} end") ==
               "password=#{q}[redacted]#{q} end"

      refute mask("{#{q}password#{q}:#{q}correct horse#{q}, #{q}x#{q}: 1}") =~ "horse"
      assert mask(~s({"password": "correct#{"\\"}u0020horse"})) == ~s({"password":"[redacted]"})
    end

    test "take out a value in single quotes up to the quote that ends it" do
      assert mask("password='don't tell' ok") == "password='[redacted]' ok"

      assert mask("password: 'abc', and the user's name") ==
               "password: '[redacted]', and the user's name"
    end

    test "take out a value that begins with $: a password or a hash, not only a reference" do
      for value <- [
            "$2b$12$R9h/cIPz0gi.URNNX3kh2O",
            "$argon2id$v=19$m=65536$c2FsdA",
            "$6$salt$hash",
            "$ecret"
          ],
          text <- [
            ~s({"password": "#{value}"}),
            "password=#{value} ok",
            ~s(password: "#{value}"),
            "Authorization: Bearer #{value}",
            "GH_TOKEN=#{value} make"
          ] do
        refute mask(text) =~ value, text
      end
    end

    test "take out the rest of the line after a colon or a spaced equals sign" do
      assert mask("the wifi password: correct horse battery staple\nnext") ==
               "the wifi password: [redacted]\nnext"

      assert mask("password = correct horse battery") == "password = [redacted]"
      assert mask(~S(log password: abc def\nnext)) == ~S(log password: [redacted]\nnext)

      # A bare `=`, as a shell or an address writes it, ends at white space.
      assert mask("GH_TOKEN=abc make test") == "GH_TOKEN=[redacted] make test"
      # In an address's query, a value must look like a secret.
      assert mask("https://x.test/?token=abc&page=2") == "https://x.test/?token=abc&page=2"

      assert mask("https://x.test/?token=abc123def&page=2") ==
               "https://x.test/?token=[redacted]&page=2"
    end

    test "leave prose after an article, and nothing that looks like a secret" do
      # Review of PR #172, defect 3: a task's name is masked as it is read.
      assert mask("Fix the token: refresh on expiry") == "Fix the token: refresh on expiry"
      assert mask("Fix the token: x7Qp9#rL2") == "Fix the token: [redacted]"
      assert mask("the password: swordfish") == "the password: [redacted]"

      assert mask("the password: correct horse battery staple") ==
               "the password: [redacted]"

      assert mask("token: refresh on expiry") == "token: [redacted]"
    end

    test "mask a short name's value only when it looks like a secret" do
      for text <- [
            "PASS: test/joseph/secrets_test.exs",
            "Pass: 2314\nFail: 0",
            "PASS=1 FAIL=0",
            "PWD=/var/lib/joseph/workspaces/joseph/fix-x",
            "pwd: /home/garth/src/joseph",
            "* pass: lint, format, tests"
          ],
          do: assert(mask(text) == text, text)

      assert mask("pass: hunter2") == "pass: [redacted]"
      assert mask("DB_PWD=hunter2") == "DB_PWD=[redacted]"
      assert mask("pw: Tr0ub4dor9xQ2 to Bob") == "pw: [redacted]"
    end

    test "mask a table's code span unless it names a type" do
      assert mask("| password | `correcthorsebatterystaple` |") == "| password | `[redacted]` |"
      assert mask("| password | `string` |") == "| password | `string` |"
      assert mask("| password | VARCHAR(255) |") == "| password | VARCHAR(255) |"
      assert mask("| password | Tr0ub4dor9xQ2 |") == "| password | [redacted] |"
    end

    test "take gitleaks' generic names' values before punctuation" do
      x = "Zx81kQp7Lm2Vn9Rt4Ws6Yb3Hd5Jf0Gc8"

      for name <- ~w(auth creds access app_key consumer_key client_key ssh_key authkey api_auth),
          text <- [
            "The #{name}: #{x}, then",
            "The #{name}: #{x}) ok",
            "The #{name}: **#{x}** ok",
            "The #{name}: <#{x}> ok",
            "The #{name}: [#{x}] ok"
          ],
          do: refute(mask(text) =~ x, text)
    end

    test "leave what follows a value on the next line, escaped or not" do
      assert mask(~S(x DB_KEY=placeholder\nBuild succeeded)) ==
               ~S(x DB_KEY=[redacted]\nBuild succeeded)

      assert mask(~S(x Authorization: Bearer abc\nBuild succeeded)) ==
               ~S(x Authorization: Bearer [redacted]\nBuild succeeded)

      report = Jason.encode!(%{outcome: "DB_KEY=placeholder\nBuild succeeded"}, pretty: true)
      assert mask(report) =~ ~S(DB_KEY=[redacted]\nBuild succeeded)
    end

    test "take out a value that begins with a bracket to the end of its line" do
      assert mask("password: [alpha, beta]\nnext") == "password: [redacted]\nnext"
      assert mask(~s(password = ["alpha", "beta"] then\nnext)) == "password = [redacted]\nnext"

      for text <- shapes(~s(log: {"password": ["alpha", "beta"], "user": "bob"} -- sent)) do
        masked = mask(text)
        refute masked =~ "alpha", text
        refute masked =~ "beta", text
      end
    end

    test "take out a quoted value that runs over lines, or never closes" do
      assert mask(~s(password = "first line\nsecond line" done)) ==
               ~s(password = "[redacted]" done)

      refute mask(Jason.encode!(%{outcome: ~s(password = "first line\nsecond line" done)})) =~
               "second"

      assert mask(~s(password = 'first\nsecond' ok)) == "password = '[redacted]' ok"
      assert mask(~s(password = "never closed\nat all)) == ~s(password = "[redacted])
    end

    test "take out what runs on from a quoted value with no break" do
      assert mask(~s(password="abc"def ok)) == ~s(password="[redacted]"[redacted] ok)
      assert mask(~s(password: "abc", next)) == ~s(password: "[redacted]", next)
      refute mask(~S(token="\\\\\\"abc123" end)) =~ "abc123"
    end

    test "take out a reference to a secret as it would the secret" do
      assert mask("GH_TOKEN=$OTHER make") == "GH_TOKEN=[redacted] make"
    end

    test "leave a value that is empty, null or already a marker" do
      for text <- ["password:", "token = null", "SECRET=", "password: [redacted]", ~s(token: "")] do
        assert mask(text) == text
      end
    end

    test "take out a long option's value" do
      assert mask("mysql --password hunter2 -u root") == "mysql --password [redacted] -u root"
      assert mask(~s(gh --token "abc def" x)) == ~s(gh --token "[redacted]" x)
      assert mask("ls --passes 3") == "ls --passes 3"
    end
  end

  describe "YAML blocks and the next line" do
    test "take out a block under a secret's name, with its modifiers and a comment" do
      for indicator <- ["|", ">", "|-", ">+", "|2", "|  # the old one", ">- # comment"] do
        text = "db:\n  password: #{indicator}\n    first\n\n    second\n  port: 5432"
        masked = mask(text)
        refute masked =~ "first", indicator
        refute masked =~ "second", indicator
        assert masked =~ "port: 5432", indicator
      end
    end

    test "take out what is indented under a name that ends its line" do
      assert mask("password:\n  hunter2\nport: 1") == "password:\n  [redacted]\nport: 1"
      assert mask("API_KEY=\n\n  YWJjZA==\nnext") == "API_KEY=\n\n  [redacted]\nnext"
    end

    test "take out the next line when a secret's name ends its line" do
      assert mask("Login\npassword:\nhunter2\nThanks") == "Login\npassword:\n[redacted]\nThanks"
    end

    test "leave the next line when it names something of its own" do
      assert mask("PASSWORD=\nPORT=4000") == "PASSWORD=\nPORT=4000"
      assert mask("password:\nport: 1") == "password:\nport: 1"
    end
  end

  describe "Authorization headers" do
    test "keep a known scheme and take out its credentials" do
      assert mask("Authorization: Bearer abc.def-123") == "Authorization: Bearer [redacted]"

      assert mask(~s(curl -H "authorization: token abc123" https://x.test)) ==
               ~s(curl -H "authorization: token [redacted]" https://x.test)

      assert mask(~s("Authorization": "Basic dXNlcjpwYXNz")) ==
               ~s("Authorization": "Basic [redacted]")

      assert mask("PROXY_AUTHORIZATION: Basic dXNlcjpwYXNz") ==
               "PROXY_AUTHORIZATION: Basic [redacted]"
    end

    test "take out the whole value, scheme and all, when the scheme is not known" do
      assert mask("Authorization: abc123") == "Authorization: [redacted]"
      assert mask("Authorization: Custom abcdefghijkl") == "Authorization: [redacted]"
      assert mask("Authorization: Opaque onlylettershere") == "Authorization: [redacted]"
    end

    test "take out a value on the next line" do
      assert mask("Authorization:\n  Bearer xyz123456\nnext") ==
               "Authorization:\n  [redacted]\nnext"
    end

    test "take out every credential of a header whose scheme has parameters" do
      digest =
        ~s(Authorization: Digest username="bob", realm="x", nonce="abc", response="6629fae49393")

      assert mask(digest) == "Authorization: Digest [redacted]"

      aws =
        "Authorization: AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/iam, " <>
          "SignedHeaders=content-type;host, Signature=5d672d79c15b13162d9279b0855cfba6"

      assert mask(aws) == "Authorization: AWS4-HMAC-SHA256 [redacted]"

      assert mask(
               ~s(curl -H "Authorization: Digest username=\\"bob\\", response=\\"xyz\\"" https://x)
             ) ==
               ~s(curl -H "Authorization: Digest [redacted]" https://x)

      assert mask("Authorization: SharedKey acct:ctzMq410TV3wS7upTBcun=") ==
               "Authorization: SharedKey [redacted]"

      for encoded <- shapes(digest), do: refute(mask(encoded) =~ "6629fae49393", encoded)
    end

    test "take out a Digest header's parameters on the lines it goes on to" do
      header = ~s(Authorization: Digest username="bob",\n response="6629fae49393", nc=1\nnext)
      masked = mask(header)
      refute masked =~ "6629fae49393"
      assert masked =~ "\nnext"
      refute mask(Jason.encode!(%{outcome: header})) =~ "6629fae49393"
    end

    test "take out a credential after Bearer or Basic anywhere" do
      assert mask("Bearer eyJhbGciOiJIUzI1NiJ9.e30.abc sent") == "Bearer [redacted] sent"

      assert mask(~s(["Authorization", "Basic dXNlcjpwYXNz"])) ==
               ~s(["Authorization","Basic [redacted]"])

      assert mask(~s|curl -H "Authorization: token $(gh auth token)"|) ==
               ~s|curl -H "Authorization: token [redacted]"|

      for text <- ["the bearer of this letter", "a basic understanding", "Basic Authentication"] do
        assert mask(text) == text
      end
    end
  end

  describe "addresses and private keys" do
    test "take out the password in an address" do
      assert mask("postgres://app:hunter2@db.test/app") == "postgres://app:[redacted]@db.test/app"
      assert mask("redis://:s3cret@cache:6379") == "redis://:[redacted]@cache:6379"
    end

    test "take out a private key, with or without its END line" do
      pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaA==\n-----END OPENSSH PRIVATE KEY-----"
      assert mask("before\n#{pem}\nafter") == "before\n[private key redacted]\nafter"

      text = "before\n-----BEGIN RSA PRIVATE KEY-----\nMIIEow\nIBAAKC"
      assert mask(text) == "before\n[private key redacted]"

      assert mask(Jason.encode!(%{key: pem})) =~ "[private key redacted]"
    end
  end

  describe "a JSON document" do
    test "loses the whole of what a secret's name holds, and keeps the rest" do
      assert mask(~s({"token": 12345, "user": {"password": ["a", "b"]}, "n": 1})) ==
               ~s({"token":"[redacted]","user":{"password":"[redacted]"},"n":1})

      github = token("ghp_", 36)

      for text <- [
            ~s({"token": {"#{github}": true}}),
            ~s({"password": {"hunter2": "x"}}),
            ~s({"auth": {"secret": [{"hunter2": 1}]}})
          ] do
        masked = mask(text)
        refute masked =~ github, text
        refute masked =~ "hunter2", text
      end

      assert mask(~s({"token": {}, "password": [], "secret": null})) ==
               ~s({"token": {}, "password": [], "secret": null})
    end

    test "keeps an Authorization header's scheme" do
      assert mask(~s({"Authorization": "Bearer abc", "x": "$TOKEN"})) ==
               ~s({"Authorization":"Bearer [redacted]","x":"$TOKEN"})

      assert mask(~s({"authorization": "Opaque abc"})) == ~s({"authorization":"[redacted]"})
    end

    test "masks a secret-looking member name of its own" do
      github = token("ghp_", 36)
      refute mask(~s({"#{github}": 1, "n": 2})) =~ github
    end

    test "takes out the value beside a name or key that names a secret" do
      env =
        ~s({"env": [{"name": "DB_PASSWORD", "value": "hunter2"}, {"name": "PORT", "value": "80"}]})

      assert mask(env) ==
               ~s({"env":[{"name":"DB_PASSWORD","value":"[redacted]"},{"name":"PORT","value":"80"}]})

      refute mask(~s({"Key": "API_TOKEN", "Value": "abc"})) =~ "abc"
    end

    test "leaves ordinary report items alone" do
      report =
        Jason.encode!(%{
          steps: ["Rotated the database password", %{checks: ["build passed", "restore passed"]}]
        })

      assert mask(report) == report

      # An item after a secret's name in an array is not taken as its value.
      assert mask(~s(["password", "reset", "done"])) == ~s(["password", "reset", "done"])
    end

    test "is kept byte for byte when nothing in it is a secret" do
      clean = Jason.encode!(%{type: "task_completed", outcome: "All done", n: 1.50}, pretty: true)
      assert mask(clean) == clean

      assert mask(~s({"key": "value", "tokens": 512})) == ~s({"key": "value", "tokens": 512})
    end

    test "is encoded again, pretty if it was, when something is taken out" do
      report = Jason.encode!(%{type: "task_completed", outcome: "GH_TOKEN=abc123"}, pretty: true)
      masked = mask(report)
      assert masked =~ "\n"
      assert Jason.decode!(masked)["outcome"] == "GH_TOKEN=[redacted]"
    end

    test "decodes JSON inside its strings, three levels down" do
      inner = Jason.encode!(%{password: "hunter2"})

      for text <- [Jason.encode!(%{a: inner}), Jason.encode!(%{a: Jason.encode!(%{b: inner})})] do
        refute mask(text) =~ "hunter2", text
      end
    end

    test "masks a string in mask_data's data as masked/1 masks it alone" do
      # Three levels of JSON inside JSON strings, the deepest holding a
      # shape only the JSON walk knows: mask_data's own wrapping takes
      # none of the levels (review of PR #172, defect 7).
      deep =
        Jason.encode!(%{a: Jason.encode!(%{b: Jason.encode!(%{session: "Tr0ub4dor9xQ2"})})})

      refute Secrets.masked(deep) =~ "Tr0ub4dor9xQ2"

      {:ok, masked} = Secrets.mask_data(%{"sender" => "x", "payload" => %{"body" => deep}})
      refute Jason.encode!(masked) =~ "Tr0ub4dor9xQ2"
    end

    test "masks a short name's value, a session's and a cookie's only when it looks like one" do
      for {text, kept} <- [
            {~s({"pass": 2314, "fail": 0}), true},
            {~s({"pwd": "/home/garth", "cwd": "/tmp"}), true},
            {~s({"pass": "12 of 12"}), true},
            {~s({"pass": "Tr0ub4dor9xQ2"}), false},
            {~s({"session": "d85e4620-b199-4e1b-bd2d-269c3b57828f"}), true},
            {~s({"session": "Tr0ub4dor9xQ2"}), false},
            {~s({"cookie": "accepted"}), true},
            {~s({"cookie": "sid=abc; theme=dark"}), false},
            {~s({"cookies": [{"name": "sid", "value": "abc", "path": "/"}]}), false},
            {~s(["--no-token", "next-arg"]), true},
            {~s(["-token", "x"]), true},
            {~s(["--pass", "2"]), true},
            {~s(["--pass", "Tr0ub4dor9xQ2"]), false},
            {~s(["-p", "8080:80"]), true},
            {~s(["-p", "myproject"]), true},
            {~s(["-p", "Tr0ub4dor9xQ2"]), false},
            {~s({"jwt": "abc"}), false}
          ] do
        if kept,
          do: assert(mask(text) == text, text),
          else: assert(mask(text) =~ "[redacted]", text)
      end

      assert mask(~s({"cookies": [{"name": "sid", "value": "abc", "path": "/"}]})) ==
               ~s({"cookies":[{"name":"sid","value":"[redacted]","path":"/"}]})
    end

    test "grows by no more than its markers however deep it is nested" do
      for depth <- [32, 600] do
        text =
          String.duplicate("[", depth) <>
            ~s({"token": "x"}) <> String.duplicate("]", depth) <> "\n"

        masked = mask(text)
        refute masked =~ ~s("x")
        assert byte_size(masked) <= byte_size(text) + byte_size("[redacted]")
      end

      nested =
        Enum.reduce(1..8, Jason.encode!(%{"token" => 1}), fn _, text -> Jason.encode!(text) end)

      assert byte_size(mask(nested)) <= byte_size(nested) + byte_size("[redacted]")
    end
  end

  describe "secret?/2" do
    test "says whether masking would change a text" do
      assert Secrets.secret?("GH_TOKEN=abc123")
      refute Secrets.secret?("All tests passed")
      refute Secrets.secret?("")
    end
  end

  describe "the version" do
    test "is a hash of the rules, the code that applies them and what it runs on" do
      raw = File.read!(RuleSet.gitleaks_path())
      fingerprint = RuleSet.fingerprint(raw, Joseph.Secrets.Rules.definitions())

      assert Secrets.version() =~ ~r/\A[0-9a-f]{16}\z/
      assert RuleSet.version(fingerprint) == Secrets.version()

      for {part, value} <- fingerprint do
        changed = Map.put(fingerprint, part, changed(value))
        refute RuleSet.version(changed) == Secrets.version(), "#{part} is not in the version"
      end
    end

    test "covers every module that decides what is masked" do
      names = Enum.map(RuleSet.sources(), &Path.basename/1)

      for module <-
            ~w(rules.ex rule_set.ex rule.ex scanner.ex json.ex yaml.ex members.ex secrets.ex) do
        assert module in names
      end

      assert Enum.all?(RuleSet.sources(), &File.exists?/1)
    end
  end

  # Gaps the security review after PR #172 found in the rules.
  describe "after the review of PR #172" do
    test "a Google API key that ends with an underscore goes whole" do
      # The last of the key's 35 characters may be `_`. The scanner reads
      # Markdown's underscores round a word as spaces, which took that
      # one off and left a key too short for the rule.
      key = "AIza" <> token("SyB", 31) <> "_"
      assert byte_size(key) == 39

      for text <- [key, "key #{key} here", "the key is #{key}", "`#{key}`", "(#{key})"],
          text <- shapes(text) do
        refute mask(text) =~ String.slice(key, 0, 20), text
      end

      assert mask("key #{key} here") == "key [redacted] here"
    end

    test "an option that turns a password off takes no value" do
      for text <- [
            "mysql --skip-password inventory",
            "mysql --no-password inventory",
            "tool --without-password inventory",
            "tool --db-skip-password inventory"
          ],
          text <- shapes(text) do
        assert mask(text) =~ "inventory", text
      end

      assert mask(~s(["mysql", "--skip-password", "inventory"])) =~ "inventory"
      assert mask("mysql --password x7Qp9zLm db") == "mysql --password [redacted] db"

      assert mask(~s(["mysql", "--password", "x7Qp9zLm"])) ==
               ~s(["mysql","--password","[redacted]"])
    end

    test "a query value before a bracket or a full stop is masked, and the punctuation stays" do
      sid = token("", 24)

      for {text, expected} <- [
            {"see [link](https://ex.test/a?sid=#{sid})",
             "see [link](https://ex.test/a?sid=[redacted])"},
            {"open https://ex.test/a?x=1&sid=#{sid}.",
             "open https://ex.test/a?x=1&sid=[redacted]."},
            {"(https://ex.test/?key=#{sid}), then", "(https://ex.test/?key=[redacted]), then"},
            {"**https://ex.test/?sid=#{sid}**", "**https://ex.test/?sid=[redacted]**"}
          ] do
        assert mask(text) == expected

        for shape <- shapes(text), do: refute(mask(shape) =~ sid, shape)
      end

      assert mask("https://ex.test/?code=abc).") == "https://ex.test/?code=abc)."
    end

    test "a name/value record under a short password name loses its value" do
      assert mask(~s({"env": [{"name": "DB_PASS", "value": "x7Qp9zLm"}]})) ==
               ~s({"env":[{"name":"DB_PASS","value":"[redacted]"}]})

      assert mask(~s([{"key": "pw", "value": "hunter2!"}])) ==
               ~s([{"key":"pw","value":"[redacted]"}])

      # As under the short name itself, a value that is no secret stays.
      plain =
        ~s({"env": [{"name": "DB_PASS", "value": "2314"}, {"name": "PASS", "value": "/home/x"}]})

      assert mask(plain) == plain

      assert mask(~s({"name": "DB_PASSWORD", "value": "2314"})) ==
               ~s({"name":"DB_PASSWORD","value":"[redacted]"})
    end

    test "the server's own login link and code are masked" do
      token = token("", 43, ~c"abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ0123456789_-")
      url = "https://joseph.example/login/link/" <> token

      cli =
        "Scan the code with a phone, or open this address in a browser:\n\n  #{url}\n\n" <>
          "Or type this code on the login page, which is how to log in the installed app:\n\n" <>
          "  7K3M-QX9Z\n\nThe link and the code are one login. It works once, for five minutes.\n"

      for text <- [url, "log in at #{url}.", cli, "login code: 0A2B-HJ4K"],
          shape <- shapes(text) do
        masked = mask(shape)
        refute masked =~ token, shape
        refute masked =~ "7K3M-QX9Z", shape
        refute masked =~ "0A2B-HJ4K", shape
      end

      assert mask(cli) =~ "/login/link/[redacted]\n"
      assert mask(cli) =~ "\n  [redacted]\n"

      # A path that only looks like one, and words near "login", stay.
      assert mask("see /login/link/short and login, user-name") ==
               "see /login/link/short and login, user-name"
    end
  end

  # Gaps the security reviews of PR #241 found.
  describe "after the reviews of PR #241" do
    # A text in which no rule can run is not scanned, which keeps a check
    # of a widget's many short strings quick. The login code's rule and
    # the record rules made every id, date and `value` key a scan.
    test "a text no rule can match stays quiet" do
      for text <- ["w-17", "hero-fire", "2026-12-23T22:46:36Z", "$value", "values", "content"] do
        assert Joseph.Secrets.Scanner.quiet?(text), text
      end

      for text <- [
            "code 7K3M-QX9Z",
            ~s({"name":"DB_PASSWORD","value":"x"}),
            "- name: TOKEN\n  value: x"
          ] do
        refute Joseph.Secrets.Scanner.quiet?(text), text
      end
    end

    test "a password with an & in it is masked whole, and a query's next parameter stays" do
      for text <- ["x --password=Tr0ub4dor&3xKq9Zv", "password=Tr0ub4dor&3xKq9Zv ok"],
          shape <- shapes(text) do
        masked = mask(shape)
        refute masked =~ "3xKq9Zv", shape
        assert masked =~ "[redacted]", shape
      end

      assert mask("https://a.example/?password=abc123x&next=y") ==
               "https://a.example/?password=[redacted]&next=y"
    end

    test "a query value is masked whatever punctuation follows it" do
      for after_value <- ~w(| ” … —then \)—see \)]\(y\) \)[b]\(x\) ） \)\( @x 🙂 \)-next ,then !),
          url = "https://example.com/a?sid=abc123def456#{after_value}",
          shape <- shapes("see #{url} now") do
        masked = mask(shape)
        refute masked =~ "abc123def456", shape
        assert masked =~ "[redacted]", shape
      end

      assert mask("[a](https://x.example/?sid=abc123def456)](y)") ==
               "[a](https://x.example/?sid=[redacted])](y)"

      assert mask("| https://x.example/?sid=abc123def456| next |") ==
               "| https://x.example/?sid=[redacted]| next |"

      # A bracket inside the value does not end it.
      assert mask("https://x.example/?token=Zx81kQ)pLm2Rt7Yw4 ok") ==
               "https://x.example/?token=[redacted] ok"

      for text <- ["https://x.example/?key=value.", "https://x.example/?token=abc)"] do
        assert mask(text) == text
      end
    end

    test "a name/value record outside a whole JSON document is masked" do
      secret = "Tr0ub4dor&3xyz"

      for text <- [
            ~s(env is {"name":"DB_PASSWORD","value":"#{secret}"} ok),
            ~s(env is {"value": "#{secret}", "name": "DB_PASSWORD"} ok),
            ~s(env is {name: 'API_TOKEN', value: '#{secret}'} ok),
            ~s({"name":"DB_PASS","value":"#{secret}"}\n{"a":1}),
            ~s(set {"key":"DB_PASS","val":"#{secret}"} and go),
            "- name: DB_PASSWORD\n  value: #{secret}\n- name: PORT\n  value: \"80\"",
            "env:\n  - name: \"GITHUB_TOKEN\"\n    value: \"#{secret}\"",
            "- name: PGPASS\n  value: '#{secret}'"
          ],
          shape <- shapes(text) do
        masked = mask(shape)
        refute masked =~ "Tr0ub4dor", shape
        assert masked =~ "[redacted]", shape
      end

      assert mask("- name: DB_PASSWORD\n  value: #{secret}\n- name: PORT\n  value: \"80\"") ==
               "- name: DB_PASSWORD\n  value: [redacted]\n- name: PORT\n  value: \"80\""

      # A record of a short name with a plain value, one that names no
      # secret, and a value that is no record's stay.
      for text <- [
            ~s(x {"name":"DB_PASS","value":"2314"} y),
            ~s(x {"name":"PORT","value":"8080"} y),
            "- name: sessionid\n  value: none",
            "- name: HOME\n  value: /root",
            ~s(the name: "token" and the value: "refresh" are words)
          ] do
        assert mask(text) == text
      end
    end

    test "a JSON record's value is masked under the other names a record uses" do
      for {text, kept} <- [
            {~s({"key":"DB_PASS","val":"x7Qp9zLm"}), "x7Qp9zLm"},
            {~s({"variable":"API_TOKEN","value":"tok-123abc"}), "tok-123abc"},
            {~s({"label":"DB_PASSWORD","value":"hunter2"}), "hunter2"},
            {~s({"name":"DB_PASSWORD","content":"hunter2"}), "hunter2"},
            {~s([["DB_PASS","x7Qp9zLm"],["PORT","80"]]), "x7Qp9zLm"},
            {~s({"name":"PGPASS","value":"x7Qp9zLm"}), "x7Qp9zLm"},
            {~s({"name":"sessionid","value":"a8f3k2m9q1"}), "a8f3k2m9q1"},
            {~s({"name":"Cookie","value":"sid=a8f3k2m9q1"}), "a8f3k2m9q1"},
            {~s({"headers":[{"name":"Authorization","value":"Bearer a8f3k2m9q1"}]}),
             "a8f3k2m9q1"},
            {~s({"headers":[["Authorization","Bearer a8f3k2m9q1"]]}), "a8f3k2m9q1"}
          ] do
        masked = mask(text)
        refute masked =~ kept, text
        assert masked =~ "[redacted]", text
      end

      assert mask(~s([["DB_PASS","x7Qp9zLm"],["PORT","80"]])) ==
               ~s([["DB_PASS","[redacted]"],["PORT","80"]])

      # A pair of words, a count under a short name and a session that is
      # a word stay.
      for text <- [
            ~s({"tags":["token","refresh"]}),
            ~s({"key":"DB_PASS","val":"2314"}),
            ~s({"name":"sessionid","value":"none"}),
            ~s({"label":"Name","value":"Garth"}),
            ~s({"items":[{"label":"API key","value":"expires 3 Jan"}]})
          ] do
        assert mask(text) == text
      end
    end

    test "the login code is masked in any wording the login page takes, and a range stays" do
      for text <- [
            "7K3M-QX9Z is the login code",
            "Log in with the code 7K3M-QX9Z",
            "Your code for Joseph is 7K3M-QX9Z",
            "type 7K3M-QX9Z on the page",
            "the login code is 7k3m-qx9z",
            "the login code is 7K3MQX9Z",
            "Sign in with code: 7k3mqx9z.",
            "login\n\n\n\n\n\n7K3M-QX9Z",
            "login\n\n\n\n\n\n7k3m-qx9z",
            "login codes: 0A2B-HJ4K and 7K3M-QX9Z",
            ~s({"code":"7K3M-QX9Z","url":"https://joseph.example/"}),
            ~s({"login_code":"7K3MQX9Z"}),
            ~s({"login_code":"7k3m-qx9z"})
          ],
          shape <- shapes(text) do
        masked = mask(shape)
        refute masked =~ ~r/7K3M-?QX9Z/i, shape
        refute masked =~ "0A2B-HJ4K", shape
      end

      # L6: a range of years or ports, a ticket's key, a word and a
      # commit near "login" stay.
      for text <- [
            "Login failed for the 2025-2026 plan",
            "see the login page\nfor ports\nport range 8000-8999",
            "login broke in TEST-1234",
            "the login form is type-safe now",
            "login fixed in 3f9a2c1d"
          ] do
        assert mask(text) == text
      end
    end

    # R5: the record rules took a comma and nothing else between the two
    # members, and in YAML a name and then its value on the next line.
    test "a name/value record over several lines, or with members between, is masked" do
      secret = "kq8zR2m1xx"

      for text <- [
            ~s(Result:\n{\n  "name": "DB_PASSWORD",\n  "value": "#{secret}"\n}),
            ~s({\n  "name": "DB_PASSWORD",\n  "value": "#{secret}"\n}\n{\n  "name": "PORT",\n  "value": "80"\n}),
            ~s(got {"name": "DB_PASSWORD", "type": "plain", "value": "#{secret}"} back),
            ~s(got {"value": "#{secret}", "type": "plain", "n": 3, "name": "DB_PASSWORD"} back),
            ~s(%{"name" => "DB_PASSWORD", "value" => "#{secret}"}),
            ~s(env:\n- value: #{secret}\n  name: DB_PASSWORD\n),
            ~s(env:\n- value: "#{secret}"\n  type: x\n  name: DB_PASSWORD\n),
            ~s(env:\n- value: |\n    #{secret}\n  name: DB_PASSWORD\n),
            ~s(env:\n- name: DB_PASSWORD # the database's\n  value: #{secret}\n),
            ~s(env:\n- name: DB_PASSWORD\n  value: |\n    #{secret}\n- name: PORT\n),
            ~s(env:\n- name: DB_PASSWORD\n  value: >-\n    #{secret}\n    #{secret}\n- name: PORT\n),
            ~s(env:\n- key: DB_PASSWORD\n  val: #{secret}\n),
            ~s(env [["DB_PASSWORD", "#{secret}"]] ok),
            ~s(env [\n  [\n    "DB_PASSWORD",\n    "#{secret}"\n  ]\n] ok)
          ],
          shape <- shapes(text) do
        masked = mask(shape)
        refute masked =~ secret, masked
        assert masked =~ "[redacted]", masked
      end

      # The next record's value is its own.
      for text <- [
            "- name: FOO\n  value: plain\n- name: DB_PASSWORD\n  valueFrom:\n    secretKeyRef: x",
            ~s(got {"name": "DB_PASSWORD"}, {"name": "PORT", "value": "80"}),
            ~s(got {"value": "80"}, {"name": "DB_PASSWORD"}),
            # R9: the value's member had no boundary before it.
            ~s(interval: "5s", name: "token")
          ],
          shape <- shapes(text) do
        assert mask(shape) == shape
      end
    end

    # Round 3: a comment, a blank line, a list or an object between the two
    # hid the value, and so did a value on the line after its name's.
    test "a record's value is masked whatever stands between its two members" do
      secret = "hunter2x9"

      for text <- [
            "- name: DB_PASSWORD\n  # the database\n  value: #{secret}\n",
            "- name: DB_PASSWORD\n\n  value: #{secret}\n",
            "- name: DB_PASSWORD\n  a: 1\n  b: 2\n  c: 3\n  d: 4\n  e: 5\n  value: #{secret}\n",
            "- name: DB_PASSWORD\n  value:\n    #{secret}\n",
            "- name: DB_PASSWORD\n  labels:\n    name: x\n    list:\n    - a\n  value: #{secret}\n",
            "- value: #{secret}\n  # a comment\n\n  name: DB_PASSWORD\n",
            "- value: |\n    abc9def\n\n    #{secret}\n  name: DB_PASSWORD\n",
            "+- name: DB_PASSWORD\n+  # a comment\n+  value: #{secret}\n",
            "> - name: DB_PASSWORD\n>   value: #{secret}\n",
            "- name: password\n  value: #{secret}\n",
            ~s(got {"name": "DB_PASSWORD", "tags": ["a", {"b": 1}], "value": "#{secret}"} back),
            ~s(got {"name": "DB_PASSWORD", "note": "a \\"b\\" c", "value": "#{secret}"} back),
            ~s(got {"name": "DB_PASSWORD", "a": 1, "b": 2, "c": 3, "d": 4, "e": 5, "f": null, ) <>
              ~s("value": "#{secret}"} back),
            ~s(got {"value": "#{secret}", "tags": {"x": ["]"]}, "name": "DB_PASSWORD"} back),
            ~s(got {"name": "DB_PASSWORD", "value": #{secret}} back),
            ~s(got {"DB_PASSWORD", "#{secret}"} back),
            "name: DB_PASSWORD, value: #{secret}",
            "{name: DB_PASSWORD, value: #{secret}}"
          ],
          shape <- shapes(text) do
        masked = mask(shape)
        refute masked =~ secret, masked
        assert masked =~ "[redacted]", masked
      end

      assert mask("-- name: DB_PASSWORD\n-  value: #{secret}\n") ==
               "-- name: DB_PASSWORD\n-  value: [redacted]\n"
    end

    # Round 3: the YAML rule read on into the next mapping.
    test "a value of another mapping, or a count beside a thing's name, stays" do
      for text <- [
            "secretKeyRef:\n  name: db-secret\n  key: password\nenv:\n  value: production\n",
            "secretKeyRef:\nname: db-secret\nkey: password\nenv:\nvalue: production\n",
            "- secretKeyRef:\n    name: db-secret\n    key: password\n- env: x\n  value: production\n",
            "name: secret\ndescription: x\nvalue: 3\n",
            "name: token, value: refresh",
            ~s(got {"name": "DB_PASSWORD", "tags": ["a"]}, {"name": "PORT", "value": "80"}),
            ~s(x = %{name: "token", value: value}),
            ~s({"PASS", "FAIL"} and {"ok", "fail"})
          ],
          shape <- shapes(text) do
        assert mask(shape) == shape
      end
    end

    # Round 4 of the review of PR #241, finding 1: once the outer record's
    # value was found, after the records nested in it, theirs were passed
    # over as lying before how far the values found reached.
    test "the records nested in a record keep their own values" do
      for text <- [
            "- name: db-credentials\n  fields:\n    - name: DB_PASSWORD\n      value: inner1x9\n" <>
              "    - name: API_KEY\n      value: inner2x9\n  value: outer3x9\n",
            ~s(got {"name":"db-credentials","fields":[{"name":"DB_PASSWORD","value":"inner1x9"},) <>
              ~s({"name":"API_KEY","value":"inner2x9"}],"value":"outer3x9"} back),
            ~s(got {"value":"outer3x9","fields":[{"value":"inner1x9","name":"DB_PASSWORD"},) <>
              ~s({"value":"inner2x9","name":"API_KEY"}],"name":"db-credentials"} back)
          ],
          shape <- shapes(text) do
        masked = mask(shape)

        for secret <- ~w(inner1x9 inner2x9 outer3x9),
            do: refute(masked =~ secret, "#{secret} in #{masked}")
      end
    end

    # Round 4, finding 2: only the first value member of a record was read,
    # and the first may be empty, null or a description of the one after it.
    test "every value member of a record is masked, not only the first" do
      secret = "hunter2x9"

      for text <- [
            ~s(got {"name":"DB_PASSWORD","value":null,"content":"#{secret}"} back),
            ~s(got {"key":"DB_PASSWORD","val":null,"value":"#{secret}"} back),
            ~s(got {"name":"DB_PASSWORD","content":"","value":"#{secret}"} back),
            ~s(got {"name":"DB_PASSWORD","content":"note","value":"#{secret}"} back),
            ~s(got {"value":null,"content":"#{secret}","name":"DB_PASSWORD"} back),
            "- name: DB_PASSWORD\n  content: x\n  value: #{secret}\n",
            "- name: DB_PASSWORD\n  value: ''\n  content: #{secret}\n",
            "- value: ''\n  name: DB_PASSWORD\n  content: #{secret}\n",
            "- value: null\n  content: #{secret}\n  name: DB_PASSWORD\n"
          ],
          shape <- shapes(text) do
        masked = mask(shape)
        refute masked =~ secret, masked
        assert masked =~ "[redacted]", masked
      end

      # The values above a name are still the record's before it.
      for text <- [
            "- name: PORT\n  value: 80\n  content: plain\n- name: DB_PASSWORD\n  valueFrom: x\n",
            ~s(got {"name":"PORT","value":"80"}, {"name":"DB_PASSWORD"})
          ],
          shape <- shapes(text) do
        assert mask(shape) == shape
      end
    end

    # R7: any pair of strings whose first is a secret's name in capitals,
    # or a header's, lost its second, and so did a person's label.
    test "a pair of words and a label's text are no name and value" do
      for text <- [
            ~s(["Authorization","Content-Type"]),
            ~s(["PASS","FAIL"]),
            ~s(["TOKEN","REFRESH"]),
            ~s(["KEY","VALUE"]),
            ~s(["DB_PASSWORD","API_KEY"]),
            ~s({"results":[["PASS","test_login"],["FAIL","x"]]}),
            ~s({"results":[["PASS","test_login_v2"],["PASS","TestLogin2"]]}),
            ~s({"label":"Token","value":"12.4k left"}),
            ~s({"label":"Token","value":12400}),
            ~s({"label":"password","value":"Password login"}),
            ~s({"label":"Password","value":"Required"}),
            ~s({"name":"API key","content":"How to rotate it"})
          ],
          shape <- [text, "it gave #{text} back", Jason.encode!(%{o: "it gave #{text} back"})] do
        assert mask(shape) == shape
      end

      for {text, secret} <- [
            {~s(["PASSWORD","swordfish"]), "swordfish"},
            {~s(["DB_PASSWORD","swordfish"]), "swordfish"},
            {~s(["TOKEN","tok_123abc"]), "tok_123abc"},
            {~s(["Authorization","Bearer a8f3k2m9q1"]), "a8f3k2m9q1"},
            {~s(["Cookie","sid=a8f3k2m9q1"]), "a8f3k2m9q1"},
            {~s({"label":"Token","value":"a8f3k2m9q1"}), "a8f3k2m9q1"},
            {~s({"name":"API key","content":"a8f3k2m9q1"}), "a8f3k2m9q1"}
          ],
          shape <- [text, "it gave #{text} back", Jason.encode!(%{o: "it gave #{text} back"})] do
        refute mask(shape) =~ secret, shape
      end
    end

    # Round 4, finding 7: a part's or an error's number shaped like a
    # login code, a person's words beside a key's name and a value left
    # out were masked.
    test "ordinary values near a code or a key's name stay" do
      for text <- [
            "Use part 12AB-34CD in the page",
            "error code 12AB-34CD",
            "Exit code: 7K3M-QX9Z",
            "firmware 3A4B-5C6D is in the app",
            "Order #7K3M-QX9Z expires on Friday",
            "Error codes:\n\n12AB-34CD\n",
            ~s({"label":"access_token","value":"Expired"}),
            ~s({"label":"DB_PASSWORD","value":"Revoked"}),
            ~s({"name":"api_key","content":"The key for the API"}),
            ~s({"name":"DB_PASSWORD","content":"The database password"}),
            ~s({"name":"GITHUB_TOKEN","content":"Token for the GitHub API."}),
            "- name: DB_PASSWORD\n  content: The database password\n",
            ~s({"DB_PASSWORD", "..."}),
            ~s({"name":"DB_PASSWORD","value":"..."}),
            ~s(["DB_PASSWORD", "…"]),
            "DB_PASSWORD: ...",
            "password: …",
            ~s(password = "..."),
            "- name: DB_PASSWORD\n  value: ...\n"
          ],
          # After a name and a colon the rest of the line is the value, so
          # "... on" there is no placeholder alone.
          shape <- shapes(text),
          not (shape =~ ~r/\ASent / and text =~ ~r/: (\.\.\.|…)\z/) do
        assert mask(shape) == shape
      end

      # The same words with a login code, a value or a password in them.
      for {text, secret} <- [
            {"Your code is 7K3M-QX9Z for the part", "7K3M-QX9Z"},
            {"Use code 7K3M-QX9Z in the app", "7K3M-QX9Z"},
            {"Try 7K3M-QX9Z", "7K3M-QX9Z"},
            {"code 7K3M-QX9Z", "7K3M-QX9Z"},
            {"Your code:\n\n7K3M-QX9Z\n", "7K3M-QX9Z"},
            {~s({"label":"access_token","value":"Summer"}), "Summer"},
            {~s({"label":"DB_PASSWORD","value":"Expired soon"}), "Expired soon"},
            {~s({"name":"DB_PASSWORD","content":"my password is hunter"}), "hunter"},
            {~s({"name":"DB_PASSWORD","content":"The password x7#q"}), "x7#q"},
            {~s({"name":"DB_PASSWORD","content":"correct horse battery staple"}), "horse"},
            {"- name: DB_PASSWORD\n  content: my password is hunter\n", "hunter"},
            {~s({"name":"DB_PASSWORD","value":"...x9"}), "...x9"},
            {"DB_PASSWORD: ..x9", "..x9"}
          ],
          shape <- shapes(text) do
        refute mask(shape) =~ secret, shape
        refute rows(shape) =~ secret, shape
      end
    end

    # Round 4, finding 4: a line's number before it, as a file reader or
    # `grep -n` prints it, hid a record's indentation and stood between
    # its members.
    test "a record in line-numbered output is masked" do
      numbers = [
        &(String.pad_leading("#{&1}", 6) <> "\t"),
        &(String.pad_leading("#{&1}", 6) <> "→"),
        &"#{&1}:",
        &if(rem(&1, 2) == 0, do: "config/app.yml:#{&1}:", else: "config/app.yml-#{&1}-"),
        &"#{&1} |",
        &(String.pad_leading("#{&1}", 3) <> " │ "),
        &(String.pad_leading("#{&1}", 4) <> " + ")
      ]

      records = [
        ["  - name: DB_PASSWORD", "    value: hunter2x9"],
        ["  - value: hunter2x9", "    name: DB_PASSWORD"],
        ["  - name: DB_PASSWORD", "    value: |", "      hunter2x9", "  - name: PORT"],
        ["    {", ~s(      "name": "DB_PASSWORD",), ~s(      "value": "hunter2x9"), "    }"],
        ["    {", ~s(      "value": "hunter2x9",), ~s(      "name": "DB_PASSWORD"), "    }"]
      ]

      for number <- numbers,
          lines <- records,
          text =
            lines |> Enum.with_index(2) |> Enum.map_join("\n", fn {l, n} -> number.(n) <> l end),
          # A YAML record whose value comes first is not read in the
          # middle of a line of prose, numbered or not.
          shape <- shapes(text),
          not (shape =~ ~r/\ASent / and text =~ "- value") do
        refute mask(shape) =~ "hunter2x9", shape
        refute rows(shape) =~ "hunter2x9", shape
      end

      for text <- [
            "     2\t  - name: PORT\n     3\t    value: 80\n",
            "12:30  - name: DB_PASSWORD\n12:31    value: lunch\n",
            "2024-01-02 name: DB_PASSWORD\n2024-01-02 value: rotated\n"
          ] do
        assert mask(text) == text
      end
    end

    # Round 4, finding 6: only 80 characters of an option's name could
    # stand before the secret's word.
    test "a secret after a long option is masked" do
      long = "--" <> Enum.map_join(1..30, "-", fn _ -> "abc" end)
      assert byte_size(long) > 110

      for option <- [long <> "-password", long <> "_api_key", "--a--b-password"],
          shape <- shapes("run #{option} hunter2x9 --verbose") do
        refute mask(shape) =~ "hunter2x9", shape
      end

      text = long <> "-no-password hunter2x9"
      assert mask(text) == text
    end

    # Round 4, finding 3: a code on a line below "code:" was masked only
    # when "login" stood near it too.
    test "a login code on a line below its label is masked" do
      for text <- [
            "Your code:\n\n    7K3M-QX9Z\n",
            "Your code is:\n7K3M-QX9Z",
            "Your verification code:\n\n7K3M-QX9Z\n\nThanks",
            "Open the page and enter this code:\n\n  7K3M-QX9Z",
            "**Code:**\n\n`7K3M-QX9Z`"
          ],
          shape <- shapes(text) do
        refute mask(shape) =~ "7K3M-QX9Z", shape
      end

      for text <- [
            "Error codes:\n\nTEST-1234\n2025-2026\n",
            "Part codes:\n\nA100-80GB\n",
            "The etag of the page:\n\n7K3M-QX9Z\n"
          ] do
        assert mask(text) == text
      end
    end

    # Round 3: the value beside a variable's name had to look like a secret
    # too, so a password of digits, of plain words or with a bracket stayed.
    test "any value beside a variable that names a secret is masked in a pair and a label" do
      for name <- ["DB_PASSWORD", "API_KEY", "GITHUB_TOKEN"],
          value <- [
            "12345678",
            "HUNTER",
            "correct horse battery staple",
            "Pa(ss)w0rd!",
            "/aB3dE5fG7hJ9",
            "9 lives cat x7#q",
            "Xk9mQ2.Vl7pR4tY",
            "Xk9mQ2.Vl7pR4",
            "required"
          ],
          text <- [
            ~s(["#{name}","#{value}"]),
            ~s({"env":[["#{name}","#{value}"],["PORT","80"]]}),
            ~s({"name":"#{name}","content":"#{value}"}),
            ~s({"label":"#{name}","value":"#{value}"}),
            ~s({"label":"#{String.downcase(name)}","value":"#{value}"})
          ],
          shape <- [text, "it gave #{text} back", Jason.encode!(%{o: "it gave #{text} back"})] do
        masked = mask(shape)
        refute masked =~ value, shape
        assert masked =~ "[redacted]", shape
      end
    end

    # R9: smaller faults in the value rules.
    test "a value is masked whole, and what follows it stays" do
      for {text, expected} <- [
            {"https://x.test/?token=abc123!def456ghi&a=b",
             "https://x.test/?token=[redacted]&a=b"},
            {"https://x.test/?token=abc123de,f456ghi and",
             "https://x.test/?token=[redacted] and"},
            {"(https://x.test/?token=abc123de), and", "(https://x.test/?token=[redacted]), and"},
            {"**https://x.test/?token=abc123de**", "**https://x.test/?token=[redacted]**"},
            {"PASSWORD=hunter2&&make test", "PASSWORD=[redacted]&&make test"},
            {"PASSWORD=hunter2&3x&&make test", "PASSWORD=[redacted]&&make test"},
            {"x;jsessionid=a1b2c3d4", "x;jsessionid=[redacted]"},
            # In a password escaped once, `\\\\n` is a backslash and an n.
            {~S(password: Tr0ub\\nK9xyz end), "password: [redacted]"},
            {~S(PASSWORD=Tr0ub\\tK9xyz make), "PASSWORD=[redacted] make"}
          ] do
        assert mask(text) == expected
      end

      # In JSON inside a JSON string it is a line break.
      masked = mask(~S(log: {"o":"{\"p\":\"password: x7Qp9zLm\\nnext line\"}"}))
      refute masked =~ "x7Qp9zLm"
      assert masked =~ "nnext line"

      for text <- [
            "a;key=itemgetter(1)",
            "sorted(a, b;key=operator.itemgetter1(x))",
            "sorted(a;key=itemgetter1(0, 1)); done"
          ] do
        assert mask(text) == text
      end
    end

    # Round 3: a bracket after a name in a path parameter made it a call,
    # and so no secret, though it never closed or stood in an address.
    test "a path parameter's value with a bracket in it is masked" do
      for {text, expected} <- [
            {"https://x/a;session=abc9defgh(ijk", "https://x/a;session=[redacted]"},
            {"a;session=abc9defgh(ijk and", "a;session=[redacted] and"},
            {"https://x/a;key=foo9bar(1)zz", "https://x/a;key=[redacted]"},
            {"a;key=foo9bar(1)zz", "a;key=[redacted]"},
            {"(https://x/a;session=abc9defgh(ijk)", "(https://x/a;session=[redacted])"}
          ] do
        assert mask(text) == expected
      end
    end

    test "a login link's token over two lines leaves the next line's words" do
      token = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

      for first <- [4, 20, 42],
          {head, tail} = String.split_at(token, first),
          break <- ["\n", "\r\n", "\n    "] do
        assert mask("GET /login/link/#{head}#{break}#{tail}\nreturns 200") ==
                 "GET /login/link/[redacted]\nreturns 200"
      end

      # Most of a token, its end cut off.
      assert mask("/login/link/#{String.slice(token, 0, 30)}") == "/login/link/[redacted]"

      text = "GET /login/link/token\nreturns 200"
      assert mask(text) == text
    end

    # R2: the rules asked for a digit and for a letter after the dash,
    # which about one printed code in seventeen does not have.
    test "every code is masked where the text says it is one, whatever its groups hold" do
      printed =
        "Open the login link, or enter this login code:\n\n  KTBC-WXYZ\n\nIt works once."

      cli =
        "Or type this code on the login page, which is how to log in the installed app:\n\n" <>
          "  KTBC-2947\n\nThe link and the code are one login.\n"

      for text <- [
            printed,
            cli,
            "Your login code: 7K3M-2947",
            "Your login code: 7432-2947",
            "The login code is **KTBC-WXYZ**.",
            "log in with code 7k3mqx9z",
            "Use 7K3M-QX9Z\n\nto log in within five minutes"
          ],
          shape <- shapes(text) do
        refute mask(shape) =~ ~r/KTBC|7K3M|7432|2947|QX9Z|WXYZ/i, shape
      end

      assert mask(~s({"login_code":"KTBC-WXYZ"})) == ~s({"login_code":"[redacted]"})
      # A person sends the code and nothing else.
      assert mask("7K3M-QX9Z") == "[redacted]"
      assert mask(Jason.encode!(%{answer: "7K3M-QX9Z"})) == ~s({"answer":"[redacted]"})
    end

    # Round 3: with no "login" within three lines a printed code was raw.
    test "a printed code is masked where the words round it go with a code" do
      codes = for n <- 10..29, do: "7K#{n}-QX9Z"

      for text <-
            [
              "Your code 7K3M-QX9Z expires in five minutes",
              "try 7K3M-QX9Z on the phone",
              "try 7K3M-QX9Z",
              "I got 7K3M-QX9Z from joseph",
              "the terminal gave me 7K3M-QX9Z from Joseph",
              ~s({"text":"7K3M-QX9Z use it on the phone"}),
              "here it is: `7K3M-QX9Z`",
              "it's 7K3M-QX9Z",
              "Codes (each works once): 7K3M-QX9Z",
              "7K3M-QX9Z is valid for five minutes",
              "Login codes:\n" <> Enum.map_join(codes, "\n", &"  #{&1}"),
              "Login codes:\n\n" <> Enum.map_join(codes, "\n", &"- #{&1}") <> "\n",
              Enum.join(codes, "\n") <> "\nare for the login page"
            ],
          shape <- shapes(text) do
        refute mask(shape) =~ "QX9Z", shape
      end
    end

    # R4: the rule for a printed code had no context.
    test "a time, a range, a size and a model's name are no login code" do
      for text <- [
            "Meeting 10AM-12PM",
            "10AM-12PM",
            "10:00AM-12PM",
            "an A100-80GB card",
            "the login node has an A100-80GB card",
            "Deploy 1Q24-4Q24 plan",
            "PR for WEB2-12AB",
            "unicode-range: U+0000-00FF",
            "FY25-FY26",
            "rooms B204-B206",
            "A000-BFFF",
            "GPT4-BASE",
            "etag 6C44-30A8",
            "the etag is 6C44-30A8 for this page",
            "SKU 12AB-34CD, two in stock",
            "Unicode code points 0A00-0A7F",
            "encode 0A00-0A7F",
            "login fixed.\nparts:\nwheel\nframe\nSKU 12AB-34CD",
            "TEST-1234",
            "2025-2026",
            "login: x509-cert, 2048-byte and 10am-12pm",
            "Login fixed in\n  TEST-1234\n  TEST-1235",
            "login fixed.\nExit code 1, abcd1234",
            "login fixed.\nExit code 1 in 3f9a2c1d"
          ],
          shape <- [text, Jason.encode!(%{outcome: text})] do
        assert mask(shape) == shape
      end
    end

    test "a login link percent-encoded or wrapped over two lines is masked" do
      token = token("", 43, ~c"abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ0123456789_-")
      {head, tail} = String.split_at(token, 30)

      for text <- [
            "https%3A%2F%2Fjoseph.example%2Flogin%2Flink%2F#{token}",
            "next=%2flogin%2flink%2f#{token}&x=1",
            "open https://joseph.example/login/link/#{head}\n#{tail}\nin a browser",
            "  https://joseph.example/login/link/#{head}\n  #{tail}"
          ],
          shape <- shapes(text) do
        masked = mask(shape)
        refute masked =~ head, shape
        refute masked =~ tail, shape
      end

      assert mask("/login/link/#{token}\nin a browser") == "/login/link/[redacted]\nin a browser"
    end

    test "a Google API key that ends with an underscore goes whole in underscore emphasis" do
      key = "AIza" <> token("SyD", 31) <> "_"

      for text <- ["_#{key}_", "__#{key}__", "_the key is #{key}_", "___#{key}___", "x _#{key}_."],
          text <- shapes(text) do
        refute mask(text) =~ String.slice(key, 0, 20), text
      end

      assert mask("_#{key}_") == "_[redacted]_"
      assert mask("__#{key}__ and _#{key}_") == "__[redacted]__ and _[redacted]_"
      assert mask("_snake_case_ and __init__") == "_snake_case_ and __init__"
    end

    test "an option is off only when the word that turns it off comes straight before the secret's" do
      value = "abcDEF123456"

      for option <- ~w(--disable-ssl-password --ask-password --prompt-api-key --prompt_token
                       --disable-auth-token --ignore-errors-token --skip-verify-token --ask-token
                       --no-cache-token),
          text <- shapes("tool #{option} #{value}") do
        refute mask(text) =~ value, text
      end

      for option <- ~w(--ask-token --disable-auth-token --prompt-api-key) do
        refute mask(Jason.encode!(%{"args" => ["tool", option, value]})) =~ value, option

        assert Secrets.mask_data(%{"argv" => ["tool", option, value]}) ==
                 {:ok, %{"argv" => ["tool", option, "[redacted]"]}}
      end

      for option <- ~w(--skip-password --mysql-skip-password --no-token --disable-password
                       --ignore_password --without-api-key) do
        assert mask("tool #{option} inventory") == "tool #{option} inventory"
      end
    end
  end

  defp changed(value) when is_binary(value), do: value <> "."
  defp changed(value) when is_list(value), do: tl(value)
  defp changed(value) when is_tuple(value), do: Tuple.insert_at(value, 0, 0)

  defp provider_tokens do
    jwt =
      "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9." <>
        "eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvIiwiaWF0IjoxNTE2MjM5MDIyfQ." <> token("", 43)

    [
      {"GitHub", token("ghp_", 36)},
      {"GitHub fine-grained", token("github_pat_", 82)},
      {"GitLab", token("glpat-", 20)},
      {"AWS", "AKIA" <> token("", 16, ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")},
      {"Anthropic", token("sk-ant-api03-", 93) <> "AA"},
      {"Claude Code OAuth", token("sk-ant-oat01-", 93) <> "AA"},
      {"Claude Code refresh", token("sk-ant-ort01-", 93) <> "AA"},
      {"OpenAI", token("sk-proj-", 74) <> "T3BlbkFJ" <> token("", 74)},
      {"Slack", "xoxb-1234567890-1234567890" <> token("", 24)},
      {"Stripe", token("sk_live_", 24)},
      {"Google", token("AIza", 35)},
      {"npm", token("npm_", 36, ~c"abcdefghijklmnopqrstuvwxyz0123456789")},
      {"Hugging Face",
       token("hf_", 34, ~c"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")},
      {"Tailscale auth", "tskey-auth-k" <> token("", 11) <> "CNTRL-" <> token("", 32)},
      {"Tailscale API", "tskey-api-k" <> token("", 11) <> "CNTRL-" <> token("", 32)},
      {"JWT", jwt}
    ]
  end

  defp token_shapes(secret) do
    [
      {"at the end", "The key is #{secret}"},
      {"alone", secret},
      {"before a space", "Use #{secret} for it"},
      {"before a full stop", "The key is #{secret}."},
      {"before a comma", "Use #{secret}, then tell me"},
      {"in brackets", "the key (#{secret}) works"},
      {"in square brackets", "the key [#{secret}] works"},
      {"in Markdown bold", "Key: **#{secret}**"},
      {"in angle brackets", "<#{secret}>"},
      {"before a colon", "#{secret}: that is the key"},
      {"in an address's path", "https://api.example.com/hook/#{secret}/send"},
      {"as an address's user", "https://#{secret}@github.com/o/r.git"},
      {"in a query", "https://x.example/a?t=#{secret}&b=1"}
    ]
  end

  # Second review of PR #241, R6: an agent's own program breaks a word that
  # is wider than its text area, and nothing marks the row as broken.
  describe "a screen's rows" do
    @broken "ghp_" <> "R7kQ2mZx9LbT4vNw8YcD1sHf6JpG3aEu5XtK"

    defp rows(text), do: Secrets.masked(text, rows: true)

    test "a token broken over two rows is masked in both, and the words round it stay" do
      for at <- [4, 12, 22, 38],
          {first, rest} = String.split_at(@broken, at),
          {before, next, border} <- [
            {"$ curl https://example.org/hooks/incoming/build/", "", ""},
            {"  $ curl https://example.org/hooks/incoming/build/", "  ", ""},
            {"│ $ curl https://example.org/hooks/incoming/build/", "│ ", " │"},
            {"  ┃  $ curl https://example.org/hooks/incoming/build/", "  ┃  ", ""}
          ] do
        text =
          "Above it.\n#{before}#{first}#{border}\n#{next}#{rest} --verbose#{border}\nBelow it."

        assert rows(text) ==
                 "Above it.\n#{before}[redacted]#{border}\n#{next}[redacted] --verbose#{border}\nBelow it."
      end
    end

    test "a value is masked over as many rows as it fills" do
      value = String.duplicate("Zq8Lm2Xv7Tn4Rb9K", 8)

      parts =
        for <<part::binary-size(40) <- binary_part(value, 0, 120)>>, do: part

      text =
        "export API_TOKEN=" <> Enum.join(parts, "\n") <> "\nZq8Lm2 done"

      assert rows(text) ==
               "export API_TOKEN=[redacted]\n[redacted]\n[redacted]\n[redacted] done"
    end

    test "so is a token broken beside another column" do
      {first, rest} = String.split_at(@broken, 22)

      text =
        "  ┃  $ curl https://example.org/#{first}     Context\n" <>
          "  ┃  #{rest} -v                             15 tokens"

      assert rows(text) ==
               "  ┃  $ curl https://example.org/[redacted]     Context\n" <>
                 "  ┃  [redacted] -v                             15 tokens"
    end

    # Third review of PR #241, finding 6.
    test "so is one beside any bar, mark, scrollbar or diff gutter" do
      {first, rest} = String.split_at(@broken, 16)

      for {before, next, border} <- [
            {"▌ ", "▌ ", ""},
            {"▎ ", "▎ ", ""},
            {"> ", "> ", ""},
            {"╎ ", "╎ ", ""},
            {"┆ ", "┆ ", ""},
            {"❯ ", "  ", ""},
            {"❯ ", "❯ ", ""},
            {"  ", "  ", " █"},
            {"  ", "  ", "▐"},
            {"+ ", "+ ", ""},
            {" 12 + ", " 13 + ", ""},
            {" 12 + ", "      ", ""}
          ] do
        text =
          "Above it.\n#{before}$ curl https://example.org/hooks/#{first}#{border}\n" <>
            "#{next}#{rest} --verbose#{border}\nBelow it."

        assert rows(text) ==
                 "Above it.\n#{before}$ curl https://example.org/hooks/[redacted]#{border}\n" <>
                   "#{next}[redacted] --verbose#{border}\nBelow it."
      end
    end

    test "a short value, one broken at its punctuation and a login code are masked in both" do
      for {before, first, rest} <- [
            {"  the config now has db_password: ", "Zebra9", "quartz"},
            {"  the config now has db_password: ", "Zebra9quartzL!", "antern4mint"},
            {"  the config now has db_password: ", "Zebra9quartzL", "!antern4mint"},
            {"  Log in to Joseph with the code ", "7K3M-", "QX9Z"},
            {"  Log in to Joseph with the code ", "7K", "3M-QX9Z"}
          ] do
        assert rows("#{before}#{first}\n  #{rest} and more") ==
                 "#{before}[redacted]\n  [redacted] and more"
      end
    end

    # A long line, long rows and many short ones, of `bytes` in all or, for
    # the short ones, a quarter of that.
    defp screens(bytes) do
      for unit <- ["a", "a ", " ", "a.b", "│ x"],
          text <- [
            String.duplicate(unit, div(bytes, byte_size(unit))),
            String.duplicate(
              String.duplicate(unit, div(1_900, byte_size(unit))) <> "\n",
              div(bytes, 4_000)
            ),
            String.duplicate(unit <> "\n", div(bytes, 4 * byte_size(unit)))
          ],
          do: text
    end

    test "long lines and many rows are read in the second a scan has" do
      # A hundred thousand bytes, which is more than a screen holds, take a
      # fast machine a twentieth of the second and leave a slow one room.
      for text <- screens(100_000), do: assert(rows(text) == text)
    end

    test "four times the text is still read in time" do
      # Ten seconds, not the one a scan has in use, which a slow machine
      # can need for this much. A scan whose time grew with the square of
      # the text would still run out of it.
      for text <- screens(400_000) do
        assert Secrets.masked(text, rows: true, timeout: 10_000) == text
      end
    end

    test "a row that begins with a name of its own is no rest of a value" do
      text = "  DB_PASSWORD=hunter2horse9\n  API_HOST=example.org\n  user: bob"
      assert rows(text) == "  DB_PASSWORD=[redacted]\n  API_HOST=example.org\n  user: bob"
    end

    test "prose and code are left as they are" do
      for text <- [
            "  Reading lib/joseph/secrets.ex and running\n  the tests of the token budget module",
            "      when is_binary(token)\n      when byte_size(id) in 1..64 do",
            "Whether `text` holds a secret: masking would change it, or it could not\nbe scanned in full.",
            File.read!("lib/joseph/secrets/scanner.ex")
          ] do
        assert rows(text) == Secrets.masked(text)
      end
    end

    test "a screen that cannot be scanned in full is withheld" do
      assert rows(String.duplicate("a", Secrets.max_bytes() + 1)) =~ "[withheld: "
    end
  end
end
