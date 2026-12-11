defmodule Mix.Tasks.Dictation.Bench do
  @shortdoc "Runs dictation's correction pass over a set of transcripts"

  @moduledoc """
  Runs the correction pass (`Joseph.Dictation.Correction`) over a set of
  transcripts and writes what it made of each, to score how well it does,
  for instance against recordings of your own voice.

      mix dictation.bench CASES.json OUT.jsonl [--llm URL] [--glossary TERMS] [--matcher]

  `CASES.json` is a list of objects with `id`, `raw` (what Whisper wrote)
  and optionally `recent` (a few recent messages), the format of the
  benchmark of 10 December 2026. Each line of `OUT.jsonl` has the `id`,
  the corrected text as `out`, the changes, how many doubtful candidates
  there were and how long the pass took.

  `--glossary` is the terms, separated by commas; without it the
  vocabulary is the server's own (the vault's glossary, the repositories
  and Joseph's names). `--llm` is a running `llama-server`, which the
  doubtful candidates go to; `--matcher` leaves the model out.

  The scoring itself is not here: the benchmark's `common.score` reads
  the output.
  """

  use Mix.Task

  alias Joseph.Dictation.{Correction, Matcher}

  @impl true
  def run(args) do
    {opts, [cases, out], _} =
      OptionParser.parse(args, strict: [llm: :string, glossary: :string, matcher: :boolean])

    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:req)

    {:ok, _} =
      Supervisor.start_link(
        [{Task.Supervisor, name: Joseph.Dictation.TaskSupervisor}, Joseph.Dictation.GPU],
        strategy: :one_for_one
      )

    backend = if opts[:matcher] || opts[:llm] == nil, do: "matcher", else: "local"

    Application.put_env(:joseph, :dictation,
      whisper_url: "unused",
      llm_url: opts[:llm],
      correction: backend
    )

    terms = if glossary = opts[:glossary], do: String.split(glossary, ~r/\s*,\s*/, trim: true)

    rows =
      cases
      |> File.read!()
      |> JSON.decode!()
      |> Enum.map(fn c ->
        context = %{terms: terms, aliases: [], rejected: MapSet.new(), recent: c["recent"] || []}
        {_sure, doubtful} = Matcher.candidates(c["raw"], terms || [])
        {micros, result} = :timer.tc(fn -> Correction.correct(c["raw"], context) end)

        %{
          id: c["id"],
          out: result.text,
          changes: Enum.map(result.changes, &Map.take(&1, [:from, :to, :by])),
          candidates: length(doubtful),
          checked: result.checked,
          seconds: micros / 1_000_000
        }
      end)

    File.write!(out, Enum.map_join(rows, "\n", &JSON.encode!/1) <> "\n")

    asked = Enum.filter(rows, & &1.checked)
    times = asked |> Enum.map(& &1.seconds) |> Enum.sort()
    median = if times == [], do: 0.0, else: Enum.at(times, div(length(times), 2))

    Mix.shell().info(
      "#{length(rows)} transcripts, #{backend}; the model was asked about #{length(asked)}, " <>
        "median #{Float.round(median, 2)} s, longest #{Float.round(List.last(times) || 0.0, 2)} s"
    )
  end
end
