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
      (`{:error, :timeout}`, `{:error, :error}`).

  A caller that gets an error withholds the text (`masked/2` does), and
  one that asks whether a text holds a secret (`secret?/2`) is told yes.

  It catches what has a known shape or a name that marks it. A secret
  with neither, such as "the password is hunter2", comes through, and so
  does one that is encoded (base64, hex, percent-encoding) or split over
  lines, unless they are read as a screen's rows (`:rows`). It over-masks by design: after `token:` the rest of the line
  goes, and a quote that never closes takes the rest of the text.
  """

  alias Joseph.Secrets.{RuleSet, Scanner}

  @max_bytes 1_048_576
  @timeout 1_000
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

    * `:timeout`, in milliseconds;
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
      true -> bounded(text, Keyword.get(opts, :timeout, @timeout), scan)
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
