defmodule Joseph.SecretsBoundsTest do
  # These time the scanner on the worst inputs and on thousands of random
  # ones. They run alone, after the tests that run side by side, so that
  # their timings mean something and they slow no other test.
  use ExUnit.Case, async: false

  alias Joseph.Secrets
  alias Joseph.Secrets.{RuleSet, Scanner}

  defp token(prefix, length) do
    :rand.seed(:exsss, {length, byte_size(prefix), 7})
    alphabet = ~c"abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"
    prefix <> for(_ <- 1..length, into: "", do: <<Enum.random(alphabet)>>)
  end

  defp mask(text) do
    {:ok, masked} = Secrets.mask(text)
    masked
  end

  describe "time" do
    test "a dotted name is read in time that grows with the text, not its square" do
      # The first use compiles the rules, which is no part of the reading.
      RuleSet.get()

      {micros, _} =
        :timer.tc(fn ->
          for count <- [64, 256, 1024] do
            name = Enum.map_join(1..count, ".", fn _ -> "component" end)
            assert mask("Load #{name} from package registry (key lookup).") =~ "registry"
          end
        end)

      # The old redactor took 60 ms for the 256-name text alone.
      assert micros < 50_000
    end

    test "nested YAML blocks are read once" do
      text =
        Enum.map_join(0..1_000, "\n", fn depth ->
          String.duplicate(" ", depth) <> "password: |"
        end) <>
          "\n" <> String.duplicate(" ", 1_001) <> "deep"

      {micros, masked} = :timer.tc(fn -> mask(text) end)
      refute masked =~ "deep"
      assert micros < 1_000_000
    end

    test "a broken JSON document is read as text, and its pairs are still found" do
      broken = ~s({"outer": {"password": "hunter2", "api_key": "abc123"}, "cut": )
      masked = mask(broken)
      refute masked =~ "hunter2"
      refute masked =~ "abc123"

      text = String.duplicate("[{", 50_000) <> ~s("password": "hunter2")
      {micros, masked} = :timer.tc(fn -> mask(text) end)
      refute masked =~ "hunter2"
      assert micros < 2_000_000
    end

    test "a line-wide allowlist runs once a line, however many findings the line holds" do
      # The generic rule's allowlists that read the whole line ran again
      # for every candidate on it: k candidates on a line of n bytes cost
      # k × n. Padding the line now adds only the cost of reading it.
      :rand.seed(:exsss, {1, 2, 3})
      alphabet = ~c"abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"

      candidates =
        Enum.map_join(1..2_000, fn _ ->
          "api_key=" <> for(_ <- 1..20, into: "", do: <<Enum.random(alphabet)>>) <> " "
        end)

      padded = candidates <> String.duplicate("word ", 180_000)

      {short, {:ok, _}} = :timer.tc(fn -> Scanner.mask(candidates) end)
      {long, {:ok, masked}} = :timer.tc(fn -> Scanner.mask(padded) end)

      refute masked =~ ~r/api_key=[A-Za-z0-9]{20}/
      assert long < 2 * short, "#{short} µs without the padding, #{long} µs with it"
    end
  end

  describe "a large text" do
    # Second review of PR #241: 0.8 MB of source took longer than the
    # second a caller waits, so a tool answer that long was withheld.
    test "1 MB of this project's source is masked within the time limit" do
      text = source()
      secret = "\ndb_password: zebra9quartz2\n"
      assert {:ok, masked} = Secrets.mask(text <> secret)
      assert masked =~ "\ndb_password: [redacted]\n"
      assert byte_size(masked) > 900_000
    end

    # Third review of PR #241, finding 5: JSON from 450 KB on took longer
    # than the second, and so did several large texts at once.
    test "so is close to 1 MB of JSON, compact, indented or of many names" do
      lines = source() |> String.split("\n") |> Enum.with_index(1)
      secret = %{"note" => "db_password: zebra9quartz2", "api_key" => "okapi7lark"}
      items = for {line, n} <- lines, do: %{"line" => n, "path" => "lib/#{n}.ex", "text" => line}
      names = Map.new(1..13_000, &{"field_#{&1}", "value number #{&1} in a few words"})

      for json <- [
            Jason.encode!([secret | Enum.take(items, 11_000)]),
            Jason.encode!([secret | Enum.take(items, 8_500)], pretty: true),
            Jason.encode!([secret, names])
          ] do
        assert byte_size(json) in 600_000..Secrets.max_bytes()
        assert {:ok, masked} = Secrets.mask(json)

        assert [%{"note" => "db_password: [redacted]", "api_key" => "[redacted]"} | rest] =
                 Jason.decode!(masked)

        assert length(rest) == length(Jason.decode!(json)) - 1
      end
    end

    # Fourth review of PR #241, finding 5: close to 1 MB of dense YAML
    # records took about a second, and records nested in records more.
    test "so is close to 1 MB of name/value records in YAML or JSON, nested or not" do
      inner =
        for i <- 1..20, into: "", do: "    - name: DB#{i}_PASSWORD\n      value: inner#{i}x9\n"

      in_json = for i <- 1..20, do: ~s|{"name":"DB#{i}_PASSWORD","value":"inner#{i}x9"}|

      texts = [
        fill("- name: DB_PASSWORD\n  value: hunter2x9\n"),
        fill("- name: API_KEY\n  content: ''\n  value: hunter2x9\n"),
        fill(1, &"- name: DB#{&1}_PASSWORD\n  value: hunter2x9\n"),
        fill("- name: db-credentials\n  fields:\n" <> inner <> "  value: outer3x9\n"),
        "log: " <> fill(1, &~s|{"name":"DB#{&1}_PASSWORD","value":"hunter2x9"}, |),
        "log: " <>
          fill(
            ~s|{"name":"db-credentials","fields":[#{Enum.join(in_json, ",")}],"value":"outer3x9"}, |
          ),
        # Round 4, finding 4: records with each line's number before it.
        fill(
          1,
          &(number(2 * &1) <>
              "- name: DB#{&1}_PASSWORD\n" <> number(2 * &1 + 1) <> "  value: hunter2x9\n")
        )
      ]

      for text <- texts do
        assert byte_size(text) in 900_000..Secrets.max_bytes()
        assert {:ok, masked} = Secrets.mask(text)
        assert masked =~ "[redacted]"
        refute masked =~ ~r/hunter2x9|inner[0-9]+x9|outer3x9/
      end
    end

    test "a large document is masked as a small one is" do
      items = [
        %{"name" => "DB_PASSWORD", "value" => "zebra9quartz2"},
        ["--token", "okapi7lark"],
        %{"session" => %{"password" => "x"}, "text" => ~s({"pw": "lark4mint"})},
        "password: tapir8fern"
      ]

      small = Jason.encode!(items)
      padding = for n <- 1..6_000, do: "nothing to see here #{n}"

      assert (items ++ padding) |> Jason.encode!() |> mask() |> Jason.decode!() ==
               Jason.decode!(mask(small)) ++ padding
    end

    test "waits for its turn while others are scanned" do
      text = source()
      callers = 2 * turns()

      results =
        1..callers
        |> Enum.map(fn _ -> Task.async(fn -> Secrets.mask(text) end) end)
        |> Task.await_many(20_000)

      assert Enum.all?(results, &match?({:ok, _}, &1))
    end

    test "gives up its wait when its own time is over" do
      locks = for n <- 1..turns(), do: {{Secrets, n}, self()}
      for lock <- locks, do: assert(:global.set_lock(lock, [node()]))

      assert Secrets.mask(source(), timeout: 60) == {:error, :timeout}
      assert {:ok, _} = Secrets.mask("password: zebra9quartz2")

      for lock <- locks, do: :global.del_lock(lock, [node()])
      assert {:ok, _} = Secrets.mask(source())
    end

    test "gives the same whether its rules run one by one or side by side" do
      lines = for n <- 1..40, do: "password: zebra#{n}quartz\n_token_: okapi#{n}lark\n"
      short = Enum.join(lines)
      padding = String.duplicate("nothing to see here\n", 6_000)

      assert mask(short <> padding) == mask(short) <> padding
    end

    test "leaves no process behind when its time is over" do
      before = Process.list()
      assert Secrets.mask(source(), timeout: 100) == {:error, :timeout}

      assert Enum.any?(1..100, fn _ ->
               Process.sleep(10)
               not Enum.any?(Process.list() -- before, &scanning?/1)
             end)
    end
  end

  # How many large texts are scanned at once, each by four processes.
  defp turns, do: max(div(System.schedulers_online(), 4), 1)

  # A line's number as `cat -n` prints it.
  defp number(n), do: String.pad_leading("#{n}", 6) <> "\t"

  # A text of close to 1 MB that repeats `unit`, or of the units `unit`
  # gives for the numbers from `from` on.
  defp fill(unit) when is_binary(unit),
    do: String.duplicate(unit, div(Secrets.max_bytes() - 10, byte_size(unit)))

  defp fill(from, unit) do
    from
    |> Stream.iterate(&(&1 + 1))
    |> Stream.map(unit)
    |> Stream.transform(0, fn part, size ->
      if size + byte_size(part) > Secrets.max_bytes() - 10,
        do: {:halt, size},
        else: {[part], size + byte_size(part)}
    end)
    |> Enum.join()
  end

  defp source do
    "lib/**/*.ex"
    |> Path.wildcard()
    |> Enum.map_join("\n", &File.read!/1)
    |> binary_part(0, 1_000_000)
    |> String.replace_invalid("")
  end

  defp scanning?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} -> Enum.any?(stack, &(elem(&1, 0) == Scanner))
      nil -> false
    end
  end

  describe "bounds" do
    test "a text over the size limit is not scanned" do
      text = String.duplicate("a", Secrets.max_bytes() + 1)
      assert Secrets.mask(text) == {:error, :too_large}
      assert Secrets.masked(text) =~ "[withheld: too long to check for secrets"
      assert Secrets.secret?(text)
    end

    test "a scan past its deadline is withheld" do
      text = String.duplicate("token=", 150_000)
      assert Secrets.mask(text, timeout: 1) == {:error, :timeout}
      assert Secrets.masked(text, timeout: 1) == "[withheld: could not be checked for secrets]"
      assert Secrets.secret?(text, timeout: 1)
    end

    test "the worst inputs for each rule finish within the match limit, in time" do
      for unit <- [
            "key=",
            "token=",
            ~s(password: "),
            "token: '",
            ~S(\\\"),
            "[{",
            "password:\n",
            "  password: |\n",
            "Authorization: ",
            "Bearer abcdefgh1 ",
            "https://a:b",
            "-----BEGIN PRIVATE KEY-----",
            "X-KEY",
            "--password ",
            ~s("password": "),
            ~S(\"token\":),
            "a.b.c.key.",
            "mysql ",
            "mysql a ",
            "mysql 'a ",
            "sshpass -x ",
            "| password | ",
            "| a password |",
            "?key=",
            "&sig=a",
            "https://a1",
            "https://" <> String.duplicate("a1", 8),
            "Cookie: a=",
            "Set-Cookie: ",
            "sk-ant-oat01-",
            "tskey-auth-",
            "**password**",
            "_password_",
            "pw:\u00A0",
            "password\uFF1A",
            "\u00A0=\u00A0",
            "--token\", \"",
            "pass",
            "login ",
            "login\n",
            "7K3M-QX9Z ",
            "7K3M-QX9Z\n",
            "code 7K3M-QX9Z ",
            "a;key=a1b2c3(",
            "a;key=a1b2c3(1) ",
            "://a;key=a1b2c3(b",
            ~s("name": "DB_PASSWORD", ),
            ~s("name":"DB_PASSWORD","a":1,"b":2,"c":3,"d":4,),
            ~s("name":"X_TOKEN") <> String.duplicate(" \n", 50) <> ",",
            ~s("value": "x", ),
            ~s("value": "),
            ~s(["DB_PASSWORD", "),
            "name: DB_PASSWORD\n",
            "name: DB_PASSWORD\n  a: b\n",
            "value: |\n",
            "value: |\n  a\n",
            "value: x\n",
            "key: a\nval: b\nc: d\n",
            ~s("value":"x","name":"p",),
            ~s("name":"DB_PASSWORD",[),
            ~s("name":"DB_PASSWORD",) <> String.duplicate("\\", 40),
            ~s({"DB_PASSWORD",),
            "name: DB_PASSWORD, value: ",
            "name: DB_PASSWORD\n  #\n",
            "name: DB_PASSWORD\n key: DB_PASSWORD\n",
            "a: 1\nname: DB_PASSWORD\nb:\n c: 1\n",
            "name: DB_PASSWORD\" ",
            "- name: DB_PASSWORD\n  value: \"x\n",
            "- name: DB_PASSWORD\n  value: |\n",
            "login 7K3M-QX9Z ",
            "login code 7k3mqx9z ",
            "login\n        \n",
            "/login/link/",
            "?sid=a1b2c3d4)",
            "--skip-password "
          ] do
        # The last lines hold the words that a record rule waits for.
        text =
          String.duplicate(unit, div(200_000, byte_size(unit))) <> "\nvalue: x\n\"value\": \"x\""

        {micros, result} = :timer.tc(fn -> Scanner.mask(text) end)
        assert {:ok, _masked} = result, unit
        assert micros < 2_000_000, "#{inspect(unit)} took #{micros} µs"
      end
    end

    # R1: the typed login code's rule could match a line's indentation in
    # two ways, so three indented lines after "login" passed the match
    # limit and the whole text was withheld.
    test "indented and blank lines after a login's words are read, and left as they are" do
      lines = fn count, width, text ->
        String.duplicate(String.duplicate(" ", width) <> text, count)
      end

      for text <- [
            "Login\n" <> lines.(3, 34, "some text here\n"),
            "login\n" <> lines.(14, 8, "\n"),
            "login\n" <> String.duplicate(String.duplicate("\\", 8) <> "\n", 30),
            ~s(<a href="/login">\n) <> lines.(4, 33, "<li>one item</li>\n"),
            "Sign in to continue\n" <> lines.(3, 56, "press a key\n"),
            "fixes login\n" <> lines.(5, 40, "| 12 ++--\n"),
            "login\n" <> lines.(200, 200, "\n") <> lines.(200, 200, "x\n"),
            "login" <> String.duplicate(" \n \t", 5_000)
          ],
          text <- [text, Jason.encode!(%{outcome: text}), "log: " <> Jason.encode!(%{o: text})] do
        {micros, result} = :timer.tc(fn -> Scanner.mask(text) end)
        assert result == {:ok, text}
        assert micros < 100_000, "#{inspect(String.slice(text, 0, 60))} took #{micros} µs"
      end
    end

    # Round 3 of the review of PR #241: an option's name was looked for from
    # every dash of a rule drawn with them, so 6,000 dashes took over a
    # second, and the text was withheld.
    test "a long run of dashes, or of options, is read in time" do
      long = String.duplicate("a", 249)

      for unit <- [
            "-",
            "--a",
            "--a-",
            "a--",
            "- -",
            "|---",
            "--token-",
            "-token",
            "--#{long} ",
            "--#{long}",
            "#{long}--",
            "--" <> String.duplicate("a-", 125) <> " ",
            "--" <> String.duplicate("no_", 83) <> " "
          ],
          text = String.duplicate(unit, div(200_000, byte_size(unit))) do
        {micros, result} = :timer.tc(fn -> Scanner.mask(text) end)
        assert result == {:ok, text}, unit
        assert micros < 500_000, "#{inspect(unit)} took #{micros} µs"
      end

      assert mask(String.duplicate("-", 6_000) <> "password zebra9quartz") ==
               String.duplicate("-", 6_000) <> "password [redacted]"
    end

    # Round 3 of the review of PR #241: each indented line of a YAML block
    # could be read in as many ways as it has spaces, so a block of eight
    # lines under `value: |` or `content: |` withheld the whole text.
    test "a YAML block of indented lines is read, and left as it is" do
      block = fn head, width, count ->
        head <> String.duplicate(String.duplicate(" ", width) <> "echo hello there\n", count)
      end

      for width <- [2, 4, 12, 40],
          count <- [8, 20, 25, 500],
          head <- [
            "value: |\n",
            "- name: GREETING\n  value: |\n",
            "write_files:\n- path: /etc/motd\n  content: |\n"
          ],
          text = block.(head, width, count),
          text <- [text, "```yaml\n" <> text <> "```\n", Jason.encode!(%{outcome: text})] do
        {micros, result} = :timer.tc(fn -> Scanner.mask(text) end)
        assert result == {:ok, text}, "#{width} spaces, #{count} lines: #{inspect(head)}"
        assert micros < 100_000, "#{inspect(head)} took #{micros} µs"
      end
    end

    test "never raises on random text, and grows by no more than its markers" do
      :rand.seed(:exsss, {1, 2, 3})

      pieces =
        [
          "password",
          "token",
          "KEY",
          ":",
          "=",
          " ",
          "\n",
          "\"",
          "'",
          "\\",
          "{",
          "[",
          "]",
          "}",
          "|"
        ] ++
          ["#", "Authorization", "Bearer ", "abc", "123", "://", "@", "é", ",", "u0022"] ++
          ["-----BEGIN PRIVATE KEY-----", "*", "_", "pw", "pass", "mysql -p", "sshpass -p "] ++
          ["Cookie:", "?sig=", "&key=", "\u00A0", "\uFF1A", "sk-ant-oat01-", "--token"]

      for _ <- 1..5_000 do
        text = Enum.map_join(1..Enum.random(1..40), fn _ -> Enum.random(pieces) end)
        assert {:ok, masked} = Scanner.mask(text), inspect(text)
        assert String.valid?(masked)
        markers = length(String.split(masked, Scanner.markers())) - 1
        assert byte_size(masked) <= byte_size(text) + 22 * markers, inspect(text)
      end
    end

    test "masking what it masked changes nothing" do
      github = token("ghp_", 36)

      for text <- [
            "GH_TOKEN=abc make test",
            "password: hunter2\nnext",
            ~s(password = "abc\"def ghi" and done),
            "password='don't tell' ok",
            ~s(password="abc"def ok),
            "db:\n  password: |\n    first\n  port: 5432",
            "Login\npassword:\nhunter2\nThanks",
            "Authorization: Digest username=\"bob\",\n response=\"x\", nc=1\nnext",
            ~s(curl -H "Authorization: token abc123" https://x.test),
            "postgres://app:hunter2@db.test/app",
            "before\n-----BEGIN RSA PRIVATE KEY-----\nMIIEow",
            "pushed #{github} today",
            ~s({"token": 12345, "user": {"password": ["a", "b"]}}),
            Jason.encode!(%{outcome: "password = \"x y\" and GH_TOKEN=abc"}, pretty: true)
          ] do
        once = mask(text)
        assert mask(once) == once, text
      end
    end

    test "a text that is not UTF-8 is scanned with its bad bytes replaced" do
      assert {:ok, masked} = Secrets.mask(<<"password: ", 0xFF, "abc">>)
      assert masked == "password: [redacted]"
    end
  end
end
