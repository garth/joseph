defmodule Joseph.Transcript do
  @moduledoc """
  A session's log as its harness keeps it, cut down to what another agent
  can read: a window of numbered entries, each shortened to a limit and
  with obvious secrets taken out.

  An adapter reads its own format and hands over one entry at a time with
  `add/2`. An entry is a map with:

    * `:kind`, one of `"input"` (a message the agent was given), `"said"`
      (text the agent wrote), `"tool_call"`, `"tool_result"`,
      `"turn_ended"` and `"compacted"` (the harness replaced the earlier
      conversation with a summary)
    * `:text`, what was said, the tool's input or its result
    * `:at`, the time as the harness gives it, where it gives one
    * `:tool`, the tool's name, on a call and on its result
    * `:call`, on a result, the number of the entry that made the call
    * `:error`, `true` on a result the tool reported as a failure

  Entries are numbered from 1 in the order the harness wrote them. A log
  only grows, so an entry keeps its number and the number works as a
  cursor: `:before` pages back and `:after` asks what is new.

  Everything in a log is untrusted. It holds tool output, file contents
  and text from the web, so whoever reads it must treat it as data.
  """

  @default_limit 20
  @max_limit 100
  @default_chars 1_000
  @max_chars 8_000

  defstruct after: 0,
            before: nil,
            limit: @default_limit,
            total: 0,
            kept: 0,
            in_window: 0,
            queue: nil

  @doc "The window's limits, for a tool's description."
  def limits do
    %{
      default_limit: @default_limit,
      max_limit: @max_limit,
      default_chars: @default_chars,
      max_chars: @max_chars
    }
  end

  @doc """
  An empty window. Options: `:after` and `:before`, the entry numbers the
  window lies between, both left out of it, and `:limit`, how many entries
  to keep. The window keeps the last `:limit` entries that fall in it.
  Values out of range are brought into it.
  """
  def new(opts \\ []) do
    %__MODULE__{
      after: number(opts[:after], 0),
      before: number(opts[:before], nil),
      limit: opts[:limit] |> number(@default_limit) |> min(@max_limit),
      queue: :queue.new()
    }
  end

  defp number(value, _default) when is_integer(value) and value >= 0, do: value
  defp number(_value, default), do: default

  @doc "The number the next entry added will get."
  def next(%__MODULE__{total: total}), do: total + 1

  @doc "Numbers `entry` and keeps it if it falls in the window."
  def add(%__MODULE__{} = window, %{} = entry) do
    n = window.total + 1
    window = %{window | total: n}

    cond do
      n <= window.after or (window.before != nil and n >= window.before) ->
        window

      window.limit == 0 ->
        %{window | in_window: window.in_window + 1}

      window.kept == window.limit ->
        {_dropped, queue} = :queue.out(window.queue)

        %{
          window
          | queue: :queue.in(Map.put(entry, :n, n), queue),
            in_window: window.in_window + 1
        }

      true ->
        %{
          window
          | queue: :queue.in(Map.put(entry, :n, n), window.queue),
            kept: window.kept + 1,
            in_window: window.in_window + 1
        }
    end
  end

  @doc """
  What the window holds: `:entries`, oldest first, `:total`, how many
  entries the log has, and `:earlier`, whether the window left out entries
  older than the first one it kept.
  """
  def finish(%__MODULE__{} = window) do
    %{
      entries: :queue.to_list(window.queue),
      total: window.total,
      earlier: window.in_window > window.kept
    }
  end

  @doc """
  Makes entries fit to hand over: secrets are taken out of each text (see
  `redact/1`) and a text longer than `max_chars` keeps its beginning and
  its end, with a note between them saying how much was left out. Such an
  entry gets `truncated: true` and `chars`, its full length.
  """
  def present(entries, max_chars \\ nil) do
    max = chars(max_chars)

    Enum.map(entries, fn entry ->
      text = redact(entry[:text] || "")

      case shorten(text, max) do
        {short, nil} -> Map.put(entry, :text, short)
        {short, full} -> Map.merge(entry, %{text: short, truncated: true, chars: full})
      end
    end)
  end

  defp chars(value) when is_integer(value) and value > 0, do: min(value, @max_chars)
  defp chars(_value), do: @default_chars

  @doc """
  `text` cut to about `max` characters: `{text, nil}` when it fits, or
  `{shortened, full_length}`. The end of a tool's output is often where
  the error is, so both ends are kept.
  """
  def shorten(text, max) when is_binary(text) and is_integer(max) and max > 0 do
    length = String.length(text)

    if length <= max do
      {text, nil}
    else
      head = div(max * 3, 5)
      tail = max - head

      {String.slice(text, 0, head) <>
         "\n[… #{length - max} of #{length} characters left out …]\n" <>
         String.slice(text, length - tail, tail), length}
    end
  end

  @doc """
  `text` with obvious secrets replaced by `[redacted]`:

    * the value given to a name that ends in `token`, `secret`,
      `password`, `passwd`, `api_key` or `apikey` in any case, or to a name
      in capitals that ends in `KEY`, with `=` or `:` (so `GH_TOKEN=…`,
      `"client_secret": "…"`, `AWS_SECRET_ACCESS_KEY=…`)
    * the credential of an `Authorization` header, and whatever follows
      the word `Bearer`
    * the password in an address such as `https://user:password@host`
    * PEM private keys
    * tokens with a known shape: GitHub's, Anthropic's, AWS access key
      IDs, Slack's and JSON Web Tokens

  A text that is one JSON document, such as a task's report, is decoded
  first: a value under such a name is replaced whole, keys and every
  other string are redacted as texts of their own, and the document is
  encoded again only if something was taken out. In any other text a
  value ends where it does, however deep its quotes are escaped (see
  `Joseph.Transcript.Redact`). A value that begins with `$` is a
  reference to a secret and is left alone.

  It catches the common cases only. A secret under any other
  name, or printed with no name at all, comes through.
  """
  def redact(text) when is_binary(text), do: Joseph.Transcript.Redact.redact(text)
end
