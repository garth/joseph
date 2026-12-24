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
    * `:arguments`, on a call whose input is a JSON object, that object
      as the harness gave it, from which `present/2` makes the text
      (`arguments/1`) once it is masked as data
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

  alias Joseph.Secrets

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
  Makes entries fit to hand over: secrets are taken out of each text
  (`Joseph.Secrets.masked/2`, which withholds a text it cannot scan in
  full) and a text longer than `max_chars` keeps its beginning and its
  end, with a note between them saying how much was left out. Such an
  entry gets `truncated: true` and `chars`, its full length.

  A call's `:arguments` are masked as one JSON document first
  (`Joseph.Secrets.mask_data/2`), so that a value known to be a secret by
  its name, or by the record it is in, is found, and only then turned into
  lines for the text. Every other string in an entry, such as a tool's
  name, which the harness or an MCP server chose, is masked too.
  """
  def present(entries, max_chars \\ nil) do
    max = chars(max_chars)

    Enum.map(entries, fn entry ->
      {arguments, entry} = Map.pop(entry, :arguments)
      text = entry |> call_text(arguments) |> Secrets.masked()
      entry = entry |> Map.delete(:text) |> Secrets.masked_strings()

      case shorten(text, max) do
        {short, nil} -> Map.put(entry, :text, short)
        {short, full} -> Map.merge(entry, %{text: short, truncated: true, chars: full})
      end
    end)
  end

  defp call_text(_entry, %{} = arguments) do
    case Secrets.mask_data(arguments) do
      {:ok, masked} -> arguments(masked)
      {:error, reason} -> Secrets.withheld(reason, arguments(arguments))
    end
  end

  defp call_text(entry, _arguments), do: entry[:text] || ""

  @doc """
  A tool's arguments with one to a line, so that a command reads as it
  was written and not as a JSON string.
  """
  def arguments(%{} = arguments) do
    arguments
    |> Enum.sort()
    |> Enum.map_join("\n", fn
      {key, value} when is_binary(value) -> "#{key}: #{value}"
      {key, value} -> "#{key}: #{Jason.encode!(value)}"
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
end
