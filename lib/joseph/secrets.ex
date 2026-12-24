defmodule Joseph.Secrets do
  @moduledoc """
  Finds secrets in text and replaces them with `[redacted]`.

  The rules are gitleaks' (v8.30.1, vendored in `priv/secrets/`, MIT
  licensed, see `dev/secrets/update.sh`) and a few of Joseph's own
  (`Joseph.Secrets.Rules`): tokens of known providers by their shape,
  private keys, values assigned to names that mark a secret (in prose,
  shell, YAML and JSON at any depth of escaping), Authorization headers,
  Bearer and Basic credentials, and passwords in addresses. A text that is
  one whole JSON document is decoded first, so a value under a secret's
  name goes whole. `Joseph.Secrets.RuleSet` says how the rules are
  loaded and `Joseph.Secrets.Scanner` how they are applied.

  Every scan is bounded, and fails closed:

    * a text over #{div(1_048_576, 1024)} KB is not scanned (`{:error, :too_large}`);
    * every pattern runs with a PCRE match limit (`{:error, :match_limit}`);
    * the scan runs in a process of its own with a deadline, one second
      unless `:timeout` says otherwise, and a heap limit
      (`{:error, :timeout}`, `{:error, :error}`);
    * a text of 100 KB or more, whose scan keeps four processors busy, is
      scanned beside no more others like it than the machine has
      processors for. It waits for its turn, for up to three seconds, and
      its second begins when it has it; a `:timeout` covers the wait too.

  A caller that gets an error withholds the text (`masked/2` does), and
  one that asks whether a text holds a secret (`secret?/2`) is told yes.

  It catches what has a known shape or a name that marks it. A secret
  with neither, such as "the password is hunter2", comes through, and so
  does one that is encoded (base64, hex, percent-encoding) or split over
  lines, unless they are read as a screen's rows (`:rows`). It over-masks
  by design: after `token:` the rest of the line goes, and a quote that
  never closes takes the rest of the text.
  """

  alias Joseph.Secrets.{RuleSet, Scanner}

  @max_bytes 1_048_576
  @timeout 1_000
  # How long a large text waits for its turn, and between two tries.
  @wait 3_000
  @retry 20
  # The most the scanning process may grow to, in words, binaries aside.
  @max_heap 16_000_000

  @doc "The largest text, in bytes, that is scanned."
  def max_bytes, do: @max_bytes

  @doc """
  The rule set's version, a hash of the gitleaks rules, Joseph's rules
  and how they are applied. A masked copy made under another version was
  made by other rules.
  """
  def version, do: RuleSet.version()

  @doc """
  `text` with its secrets replaced, as `{:ok, masked}`, or `{:error,
  reason}` when it could not be scanned in full: `:too_large`,
  `:match_limit`, `:timeout` or `:error`. Options:

    * `:timeout`, in milliseconds, with the time a large text waits for
      others to be scanned;
    * `:rows`, true for the rows of a screen: a secret broken over two
      rows or more is found as well (see `Joseph.Secrets.Scanner.mask_rows/1`).
  """
  def mask(text, opts \\ []) when is_binary(text) do
    level = Keyword.get(opts, :level, 0)
    rows? = Keyword.get(opts, :rows, false)
    scan = if rows?, do: &Scanner.mask_rows/1, else: &Scanner.mask(&1, level)

    cond do
      byte_size(text) > @max_bytes -> {:error, :too_large}
      not rows? and Scanner.quiet?(text) -> {:ok, text}
      byte_size(text) < Scanner.parallel_from() -> bounded(text, opts[:timeout] || @timeout, scan)
      true -> in_turn(text, opts[:timeout], scan)
    end
  end

  @doc """
  `text` with its secrets replaced, or, when it could not be scanned in
  full, a placeholder that says it was withheld (`withheld/2`). Takes the
  options of `mask/2`.
  """
  def masked(text, opts \\ []) when is_binary(text) do
    case mask(text, opts) do
      {:ok, masked} -> masked
      {:error, reason} -> withheld(reason, text)
    end
  end

  @doc """
  Whether `text` holds a secret: masking would change it, or it could not
  be scanned in full. Takes the options of `mask/2`.
  """
  def secret?(text, opts \\ []) when is_binary(text), do: mask(text, opts) != {:ok, text}

  @doc """
  `data`, a map or a list as JSON holds it, with its secrets replaced, as
  `{:ok, masked}`, or `{:error, reason}` as `mask/2` gives it. It is masked
  as one JSON document: every string, member names included, and the
  whole value under a secret's name (see `Joseph.Secrets.Json`). What
  comes back unchanged is `data` itself; anything changed comes back as
  JSON decodes it, with string keys. Data JSON cannot encode is an error.
  The document made here takes none of the levels of JSON inside JSON
  strings that are decoded, so a string in `data` is masked as `masked/2`
  masks it alone. Takes the options of `mask/2`.
  """
  def mask_data(data, opts \\ []) when is_map(data) or is_list(data) do
    with {:ok, json} <- encode(data),
         {:ok, masked} <- mask(json, Keyword.put(opts, :level, -1)) do
      if masked == json, do: {:ok, data}, else: {:ok, Jason.decode!(masked)}
    end
  end

  defp encode(data) do
    case Jason.encode(data) do
      {:ok, json} -> {:ok, json}
      {:error, _reason} -> {:error, :error}
    end
  end

  @doc """
  `term` with every string in it masked one by one (`masked/2`, so a
  string that cannot be scanned is withheld), through maps and lists. Map
  keys and structs, such as a `DateTime`, are left as they are. For data
  whose keys are the server's own; data with keys from elsewhere goes
  through `mask_data/2`.
  """
  def masked_strings(term, opts \\ [])
  def masked_strings(text, opts) when is_binary(text), do: masked(text, opts)
  def masked_strings(%_{} = struct, _opts), do: struct

  def masked_strings(map, opts) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, masked_strings(value, opts)} end)

  def masked_strings(list, opts) when is_list(list), do: Enum.map(list, &masked_strings(&1, opts))
  def masked_strings(other, _opts), do: other

  @doc "What stands in for a text that could not be scanned, for `reason`."
  def withheld(:too_large, text),
    do: "[withheld: too long to check for secrets (#{String.length(text)} characters)]"

  def withheld(_reason, _text), do: "[withheld: could not be checked for secrets]"

  @doc "Whether `text` is one of the placeholders `withheld/2` writes."
  def withheld?(text) when is_binary(text), do: String.starts_with?(text, "[withheld: ")
  def withheld?(_text), do: false

  # A large text's scan, when one of the machine's turns is free. A turn is
  # a lock that belongs to the calling process, so it is given back should
  # that process end, and it works where the application is not started.
  defp in_turn(text, timeout, scan) do
    begun = now()
    left = fn -> timeout && max(timeout - (now() - begun), 0) end

    case turn(begun + (timeout || @wait)) do
      nil ->
        {:error, :timeout}

      turn ->
        try do
          bounded(text, left.() || @timeout, scan)
        after
          :global.del_lock(turn, [node()])
        end
    end
  end

  defp turn(until) do
    1..max(div(System.schedulers_online(), Scanner.parallel()), 1)
    |> Enum.map(&{{__MODULE__, &1}, make_ref()})
    |> Enum.shuffle()
    |> Enum.find(&:global.set_lock(&1, [node()], 0))
    |> case do
      nil ->
        if now() < until do
          Process.sleep(@retry)
          turn(until)
        end

      turn ->
        turn
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # The scan in a process of its own, killed at the deadline or when its
  # heap passes the limit. Nothing links it to the caller, so a fault in
  # it cannot reach the caller, and the caller needs no supervisor.
  defp bounded(text, timeout, scan) do
    parent = self()
    ref = make_ref()

    {pid, monitor} =
      :erlang.spawn_opt(
        fn -> send(parent, {ref, scan.(text)}) end,
        [:monitor, {:max_heap_size, %{size: @max_heap, kill: true, error_logger: false}}]
      )

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        receive do
          {^ref, result} -> result
        after
          0 -> {:error, :error}
        end
    after
      timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])

        receive do
          {^ref, _result} -> :ok
        after
          0 -> :ok
        end

        {:error, :timeout}
    end
  end
end
