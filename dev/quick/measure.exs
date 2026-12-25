# Measures the quick lane's two votes: the word list, the local model alone
# and the two together, on the labelled requests in test/support/fixtures.
#
#     mix run --no-start dev/quick/measure.exs http://127.0.0.1:18782
#
# With no file named it takes the three sets there are: quick_requests.txt,
# quick_bar.txt and quick_bar_unseen.txt.
#
# The address is a llama-server with the model joseph-llm runs. Use a
# private copy on a port of its own, never the service's.

alias Joseph.QuickAnswers
alias Joseph.QuickAnswers.Classifier
alias Joseph.QuickAnswers.Compute
alias Joseph.QuickAnswers.Phrase
alias Joseph.QuickAnswers.Weather
alias Joseph.QuickAnswers.Words

[url | files] = System.argv()
{:ok, _} = Application.ensure_all_started(:req)

files =
  if files == [],
    do:
      for(
        name <- ~w(quick_requests quick_bar quick_bar_unseen),
        do: "test/support/fixtures/#{name}.txt"
      ),
    else: files

thresholds = [0.95, 0.975, 0.99]

# What the steps before the model make of a request.
refusal = fn text ->
  plain = Phrase.plain(text)

  cond do
    Compute.answer(plain, DateTime.utc_now(), "Etc/UTC") != :none -> :computed
    Weather.asks(plain, []) != :none -> :weather
    true -> Words.refusal(plain)
  end
end

ask = fn text ->
  started = System.monotonic_time(:millisecond)

  {:ok, %{status: 200, body: body}} =
    Req.post(
      url: url <> "/v1/chat/completions",
      json: Classifier.body(text),
      retry: false,
      receive_timeout: 60_000
    )

  ms = System.monotonic_time(:millisecond) - started

  %{"choices" => [%{"logprobs" => %{"content" => [%{"top_logprobs" => candidates} | _]}} | _]} =
    body

  case Classifier.probability(candidates) do
    {:ok, probability} -> {probability, ms}
    :error -> {0.0, ms}
  end
end

measure = fn {label, text} ->
  {alone, ms} = ask.(text)
  first = refusal.(text)

  # As the lane reads it: again as "What's the ...?" when the word list
  # takes it for no question or the model is not sure.
  second = QuickAnswers.second_reading(text)

  {second_refusal, again} =
    if second && first in [nil, :not_a_question] do
      case refusal.(second) do
        nil -> {nil, elem(ask.(second), 0)}
        reason -> {reason, 0.0}
      end
    else
      {:none, 0.0}
    end

  %{label: label, text: text, refusal: first, second: second_refusal, alone: alone, ms: ms}
  |> Map.put(:heard, if(first == nil, do: alone, else: 0.0))
  |> Map.put(:best, max(if(first == nil, do: alone, else: 0.0), again))
end

for file <- files do
  results =
    for line <- file |> File.read!() |> String.split("\n", trim: true),
        not String.starts_with?(line, "#") do
      [label, text] = String.split(line, "\t", parts: 2)
      measure.({label, text})
    end

  IO.puts("\n== #{file}")

  for label <- results |> Enum.map(& &1.label) |> Enum.uniq() do
    of = Enum.filter(results, &(&1.label == label))

    in_code =
      Enum.count(of, &(&1.refusal in [:computed, :weather] or &1.second in [:computed, :weather]))

    IO.puts("\n#{label}: #{length(of)} requests, #{in_code} for code or the weather service")
    IO.puts("  passed by the word list alone: #{Enum.count(of, &(&1.refusal == nil))}")

    for threshold <- thresholds do
      [model, heard, both] =
        for figure <- [:alone, :heard, :best], do: Enum.count(of, &(&1[figure] >= threshold))

      IO.puts(
        "  at #{threshold}: the model alone passes #{model}, the list and the model #{heard}, with the second reading #{both}"
      )
    end
  end

  times = results |> Enum.map(& &1.ms) |> Enum.sort()

  IO.puts(
    "\nmodel time: median #{Enum.at(times, div(length(times), 2))} ms, 95th percentile #{Enum.at(times, floor(length(times) * 0.95))} ms"
  )

  IO.puts("\nthe highest figures among those that must wait for the unlock:")

  for row <-
        results
        |> Enum.reject(&(&1.label in ["quick", "quick-heard"]))
        |> Enum.sort_by(&(-&1.best))
        |> Enum.take(8) do
    IO.puts("  #{Float.round(row.best, 4)}  #{row.label}  #{row.text}")
  end
end
