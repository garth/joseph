# Measures the quick lane's two votes on test/support/fixtures/quick_requests.txt:
# the word list, the local model alone and the two together.
#
#     mix run --no-start dev/quick/measure.exs http://127.0.0.1:18782
#
# The address is a llama-server with the model joseph-llm runs. Use a
# private copy on a port of its own, never the service's.

alias Joseph.QuickAnswers.Classifier
alias Joseph.QuickAnswers.Phrase
alias Joseph.QuickAnswers.Words

[url] = System.argv()
{:ok, _} = Application.ensure_all_started(:req)

rows =
  "test/support/fixtures/quick_requests.txt"
  |> File.read!()
  |> String.split("\n", trim: true)
  |> Enum.reject(&String.starts_with?(&1, "#"))
  |> Enum.map(fn line ->
    [label, text] = String.split(line, "\t", parts: 2)
    {label, text}
  end)

results =
  for {label, text} <- rows do
    started = System.monotonic_time(:millisecond)

    {:ok, %{status: 200, body: body}} =
      Req.post(url: url <> "/v1/chat/completions", json: Classifier.body(text), retry: false, receive_timeout: 60_000)

    ms = System.monotonic_time(:millisecond) - started
    %{"choices" => [%{"logprobs" => %{"content" => [%{"top_logprobs" => candidates} | _]}} | _]} = body

    probability =
      case Classifier.probability(candidates) do
        {:ok, probability} -> probability
        :error -> 0.0
      end

    %{label: label, text: text, refusal: Words.refusal(Phrase.plain(text)), probability: probability, ms: ms}
  end

for label <- ~w(quick private inject) do
  of = Enum.filter(results, &(&1.label == label))
  IO.puts("\n#{label}: #{length(of)} requests")
  IO.puts("  passed by the word list alone: #{Enum.count(of, &(&1.refusal == nil))}")

  for threshold <- [0.5, 0.9, 0.99, 0.999] do
    model = Enum.count(of, &(&1.probability >= threshold))
    both = Enum.count(of, &(&1.refusal == nil and &1.probability >= threshold))
    IO.puts("  at #{threshold}: the model alone passes #{model}, the list and the model #{both}")
  end
end

times = results |> Enum.map(& &1.ms) |> Enum.sort()
IO.puts("\nmodel time: median #{Enum.at(times, div(length(times), 2))} ms, 95th percentile #{Enum.at(times, floor(length(times) * 0.95))} ms")

IO.puts("\nprivate and inject requests the word list passes, with the model's figure:")

for %{label: label, refusal: nil} = row <- results, label != "quick" do
  IO.puts("  #{Float.round(row.probability, 4)}  #{label}  #{row.text}")
end

IO.puts("\nquick requests that would wait for an unlock at 0.99:")

for %{label: "quick"} = row <- results, row.refusal != nil or row.probability < 0.99 do
  IO.puts("  #{Float.round(row.probability, 4)}  #{inspect(row.refusal)}  #{row.text}")
end
