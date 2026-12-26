defmodule Joseph.SecretsBoundsTest do
  # These measure the scanner on the worst inputs and on thousands of
  # random ones. They run alone, after the tests that run side by side, so
  # that what they measure is the scanner's own and they slow no other test.
  #
  # None of them goes by the clock, which says as much about what else the
  # machine is doing as about the scanner. A scan's speed is judged by the
  # work it does (`work/1`), and a test of what is masked gives the scan
  # `@patience` in place of the second a caller of the server's waits. That
  # second is tested on its own, under "the time a caller waits".
  use ExUnit.Case, async: false

  alias Joseph.Secrets
  alias Joseph.Secrets.{RuleSet, Scanner}

  defp token(prefix, length) do
    :rand.seed(:exsss, {length, byte_size(prefix), 7})
    alphabet = ~c"abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"
    prefix <> for(_ <- 1..length, into: "", do: <<Enum.random(alphabet)>>)
  end

  # Milliseconds for a scan whose speed is not the point.
  @patience 50_000

  defp mask(text) do
    {:ok, masked} = Secrets.mask(text, timeout: @patience)
    masked
  end

  # The work `fun` takes, in reductions, and what it returns. A reduction is
  # the virtual machine's unit of work, about one function call, and a
  # pattern is charged for as it runs, so one that backtracks, or text read
  # again and again, counts. The same work gives the same number, to about
  # one in a hundred, however busy the machine is: a hundred thousand take
  # a millisecond or two on one processor.
  #
  # Compiling a pattern is hardly charged for and costs more than running it
  # on a line, so compiles are counted on their own: see `compiles/1`.
  # `RuleSet` compiles the rules once, before the count begins.
  #
  # It is the whole virtual machine's count, since a large text is scanned
  # by several processes, and nothing else is at work while these tests
  # run. `fun` runs in a process of its own because clearing up a large
  # heap is charged for too, and a test's heap holds what came before.
  defp work(fun) do
    RuleSet.get()

    Task.await(
      Task.async(fn ->
        compiles(fn ->
          {before, _} = :erlang.statistics(:exact_reductions)
          result = fun.()
          {later, _} = :erlang.statistics(:exact_reductions)
          {later - before, result}
        end)
      end),
      :infinity
    )
  end

  # What `fun` returns, once it is sure that `fun` and the processes it
  # starts compiled no more patterns than a text may take: a scan that
  # compiles several for each line is slow however little work it is charged
  # for. A pattern is compiled by `:re.compile`, by `:re.import`, and by a
  # run that is given anything but a compiled one, as `Regex` gives for one
  # written in a module.
  #
  # The records are the texts that take the most today, up to 29,000. The
  # YAML patterns that `RuleSet` keeps compiled would add over 200,000.
  @compiles 40_000
  defp compiles(fun) do
    counter = spawn_link(fn -> count(0) end)
    compiled = {:re_pattern, :_, :_, :_, :_}
    calls = [{:re, :compile, 1}, {:re, :compile, 2}, {:re, :import, 1}]

    runs = [
      {{:re, :run, 2}, [{[:_, compiled], [], [{:message, false}]}, {[:_, :_], [], []}]},
      {{:re, :run, 3}, [{[:_, compiled, :_], [], [{:message, false}]}, {[:_, :_, :_], [], []}]}
    ]

    for call <- calls, do: :erlang.trace_pattern(call, true, [])
    for {call, match} <- runs, do: :erlang.trace_pattern(call, match, [])
    :erlang.trace(self(), true, [:call, :set_on_spawn, {:tracer, counter}])

    result = fun.()

    :erlang.trace(self(), false, [:call, :set_on_spawn])
    delivered = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^delivered} -> :ok
    end

    for call <- calls ++ Enum.map(runs, &elem(&1, 0)), do: :erlang.trace_pattern(call, false, [])
    send(counter, {:count, self()})

    receive do
      {^counter, count} -> assert count < @compiles, "#{count} patterns compiled"
    end

    result
  end

  defp count(count) do
    receive do
      {:trace, _pid, :call, _call} -> count(count + 1)
      {:count, from} -> send(from, {self(), count})
    end
  end

  describe "time" do
    test "a dotted name is read in time that grows with the text, not its square" do
      [short, long] =
        for count <- [256, 1024] do
          name = Enum.map_join(1..count, ".", fn _ -> "component" end)
          text = "Load #{name} from package registry (key lookup)."
          {work, masked} = work(fn -> mask(text) end)
          assert masked =~ "registry"
          work
        end

      # Four times the text. The old redactor took 60 ms for the short one.
      assert long < 6 * short, "#{short} reductions for 256 names, #{long} for 1024"
      assert long < 150_000, "#{long} reductions"
    end

    test "nested YAML blocks are read once" do
      text =
        Enum.map_join(0..1_000, "\n", fn depth ->
          String.duplicate(" ", depth) <> "password: |"
        end) <>
          "\n" <> String.duplicate(" ", 1_001) <> "deep"

      {work, masked} = work(fn -> mask(text) end)
      refute masked =~ "deep"
      assert work < 7_000_000, "#{work} reductions"
    end

    test "a broken JSON document is read as text, and its pairs are still found" do
      broken = ~s({"outer": {"password": "hunter2", "api_key": "abc123"}, "cut": )
      masked = mask(broken)
      refute masked =~ "hunter2"
      refute masked =~ "abc123"

      text = String.duplicate("[{", 50_000) <> ~s("password": "hunter2")
      {work, masked} = work(fn -> mask(text) end)
      refute masked =~ "hunter2"
      assert work < 1_000_000, "#{work} reductions"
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

      padding = String.duplicate("word ", 180_000)

      {alone, {:ok, _}} = work(fn -> Scanner.mask(candidates) end)
      {reading, {:ok, _}} = work(fn -> Scanner.mask("api_key " <> padding) end)
      {both, {:ok, masked}} = work(fn -> Scanner.mask(candidates <> padding) end)

      refute masked =~ ~r/api_key=[A-Za-z0-9]{20}/

      assert both < 2 * (alone + reading),
             "#{alone} reductions for the candidates, #{reading} for the padding, #{both} for both"
    end
  end

  describe "a large text" do
    # Second review of PR #241: 0.8 MB of source took longer than the
    # second a caller waits, so a tool answer that long was withheld.
    test "1 MB of this project's source is masked for the work a second holds" do
      text = source() <> "\ndb_password: zebra9quartz2\n"
      masked = mask_large(text, 32_000_000)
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
        masked = mask_large(json, 22_000_000)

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
        masked = mask_large(text, 45_000_000)
        assert masked =~ "[redacted]"
        refute masked =~ ~r/hunter2x9|inner[0-9]+x9|outer3x9/
      end
    end

    # The work above fits in a second only if four processors share it.
    test "is scanned by several processes at once, which do most of the work" do
      parallel = Scanner.parallel()
      test = self()

      # None may go on until all of them have begun.
      scans =
        Task.async(fn ->
          Scanner.side_by_side(1..parallel, fn n ->
            send(test, {:begun, self()})

            receive do
              :go -> n
            end
          end)
        end)

      begun =
        for _ <- 1..parallel do
          assert_receive {:begun, pid}, 30_000
          pid
        end

      for pid <- begun, do: send(pid, :go)
      assert parallel == 4
      assert scans |> Task.await(:infinity) |> Enum.sort() == Enum.to_list(1..parallel)

      text = source()

      {all, own} =
        work(fn ->
          {:reductions, before} = Process.info(self(), :reductions)
          {:ok, _masked} = Scanner.mask(text)
          {:reductions, later} = Process.info(self(), :reductions)
          later - before
        end)

      assert own < all / 2, "#{own} of #{all} reductions in the process that asked"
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
      locks = take_turns()
      callers = for _ <- 1..(2 * turns()), do: Task.async(fn -> mask(text) end)

      # Each comes to wait for a turn, and with every turn taken none of
      # their texts is scanned. (A caller's own first look at its text, to
      # see whether there is anything in it to scan, needs no turn.)
      for %{pid: pid} <- callers, do: await(fn -> inside?(pid, {Secrets, :turn}) end)
      asking = for %{pid: pid} <- callers, do: pid

      refute Enum.any?(1..20, fn _ ->
               Process.sleep(10)
               Enum.any?(Process.list() -- asking, &scanning?/1)
             end)

      assert Task.yield_many(callers, 0) |> Enum.all?(fn {_task, result} -> result == nil end)

      give_back(locks)
      assert [masked] = callers |> Task.await_many(:infinity) |> Enum.uniq()
      assert masked == mask(text)
    end

    test "gives up its wait when its own time is over" do
      locks = take_turns()
      assert Secrets.mask(source(), timeout: 60) == {:error, :timeout}
      # A small text waits for no turn.
      assert mask("password: zebra9quartz2") == "password: [redacted]"

      give_back(locks)
      assert mask(source()) =~ "defmodule"
    end

    test "gives the same whether its rules run one by one or side by side" do
      lines = for n <- 1..40, do: "password: zebra#{n}quartz\n_token_: okapi#{n}lark\n"
      short = Enum.join(lines)
      padding = String.duplicate("nothing to see here\n", 6_000)

      assert mask(short <> padding) == mask(short) <> padding
    end

    # The scan is held still, so that it cannot come to its own end before
    # anyone looks: only being stopped ends it.
    test "leaves no process behind when its time is over" do
      before = Process.list()
      text = source()
      caller = Task.async(fn -> Secrets.mask(text, timeout: 2_000) end)

      held = hold(fn -> Process.list() -- [caller.pid | before] end)
      assert Task.await(caller, :infinity) == {:error, :timeout}

      assert Enum.any?(1..100, fn _ ->
               Process.sleep(10)
               not Enum.any?(held, &Process.alive?/1)
             end)
    end
  end

  # What a caller of the server's gets, who gives no time-out. On a busy
  # machine a scan may well miss its second, and is then an error, so what
  # is tested is that nothing is given up sooner than it should be.
  describe "the time a caller waits" do
    test "is a second for the scan" do
      text = source()
      {micros, result} = :timer.tc(fn -> Secrets.mask(text) end)

      case result do
        {:ok, masked} -> assert masked == mask(text)
        error -> assert {error, micros >= 1_000_000} == {{:error, :timeout}, true}
      end
    end

    test "is three seconds for a large text's turn, and what gets none is withheld" do
      text = source() <> "\ndb_password: zebra9quartz2\n"
      locks = take_turns()
      {micros, masked} = :timer.tc(fn -> Secrets.masked(text) end)
      give_back(locks)

      assert masked == "[withheld: could not be checked for secrets]"
      assert micros >= 3_000_000
    end
  end

  # A large text, masked for no more than `most` work: about half as much
  # again as it takes today, which four processors do in the second its
  # caller waits.
  defp mask_large(text, most) do
    {work, masked} = work(fn -> mask(text) end)
    assert work < most, "#{work} reductions for #{inspect(String.slice(text, 0, 60))}"
    masked
  end

  # How many large texts are scanned at once, each by four processes.
  defp turns, do: max(div(System.schedulers_online(), 4), 1)

  # Every turn there is, held by this process until it gives them back.
  defp take_turns do
    locks = for n <- 1..turns(), do: {{Secrets, n}, self()}
    for lock <- locks, do: assert(:global.set_lock(lock, [node()]))
    locks
  end

  defp give_back(locks), do: for(lock <- locks, do: :global.del_lock(lock, [node()]))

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

  # The processes among those `list` gives that are scanning, suspended, as
  # soon as there are any.
  defp hold(list) do
    case Enum.filter(list.(), &(scanning?(&1) and suspend(&1))) do
      [] -> hold(list)
      held -> held
    end
  end

  defp suspend(pid) do
    :erlang.suspend_process(pid)
  rescue
    # It has ended since.
    ArgumentError -> false
  end

  defp scanning?(pid), do: inside?(pid, {Scanner, :_})

  # Whether `pid` is now in a function of the module, or in that one.
  defp inside?(pid, {module, name}) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} ->
        Enum.any?(stack, &(elem(&1, 0) == module and name in [:_, elem(&1, 1)]))

      nil ->
        false
    end
  end

  # Until `check` is true. ExUnit's own limit ends a wait for what never
  # comes.
  defp await(check) do
    unless check.() do
      Process.sleep(5)
      await(check)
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

    # A text four times as long may take little more than four times the
    # work: a rule that reads a text again for every match in it takes
    # sixteen. The limit on the work itself is for a rule that is slow
    # however long the text. Login codes and addresses with a key in them
    # are the dearest by far.
    #
    # It reads twenty megabytes in all, so ExUnit's minute, which is there
    # for a test that hangs, is five here.
    @tag timeout: 300_000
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
        [quarter, whole] =
          for size <- [50_000, 200_000] do
            text =
              String.duplicate(unit, div(size, byte_size(unit))) <>
                "\nvalue: x\n\"value\": \"x\""

            {work, result} = work(fn -> Scanner.mask(text) end)
            assert {:ok, _masked} = result, unit
            work
          end

        most =
          cond do
            unit =~ ~r/7k3m-?qx9z/i -> 90_000_000
            unit =~ ";key=a1b2c3(" -> 40_000_000
            true -> 9_000_000
          end

        assert whole < most, "#{inspect(unit)} took #{whole} reductions"

        assert whole < 5 * quarter,
               "#{inspect(unit)} took #{quarter} reductions, and #{whole} for four times as much of it"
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
        {work, result} = work(fn -> Scanner.mask(text) end)
        assert result == {:ok, text}
        assert work < 1_000_000, "#{inspect(String.slice(text, 0, 60))} took #{work} reductions"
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
        {work, result} = work(fn -> Scanner.mask(text) end)
        assert result == {:ok, text}, unit
        assert work < 3_000_000, "#{inspect(unit)} took #{work} reductions"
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
        {work, result} = work(fn -> Scanner.mask(text) end)
        assert result == {:ok, text}, "#{width} spaces, #{count} lines: #{inspect(head)}"
        assert work < 400_000, "#{inspect(head)} took #{work} reductions"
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
      assert mask(<<"password: ", 0xFF, "abc">>) == "password: [redacted]"
    end
  end
end
