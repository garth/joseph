defmodule Joseph.QuickHelpers do
  @moduledoc """
  Turns the quick lane on for a test, with stubs in place of the local
  model and the outside services. Tests that use it cannot be async: the
  settings and the stubs are shared by every process.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Joseph.QuickAnswers.Limiter
  alias Joseph.QuickAnswers.Weather

  @doc """
  Turns the quick lane on with `overrides`, and dictation with the local
  model's address, and puts both back when the test ends.
  """
  def enable_quick(overrides \\ []) do
    Joseph.DictationHelpers.enable_dictation(llm_url: "http://llm.test")
    before = Application.get_env(:joseph, :quick_answers, [])

    Application.put_env(
      :joseph,
      :quick_answers,
      Keyword.merge(before, [enabled: true] ++ overrides)
    )

    Limiter.reset()
    Weather.forget()

    on_exit(fn ->
      Application.put_env(:joseph, :quick_answers, before)
      Weather.forget()
    end)

    :ok
  end

  @doc """
  A stub for the local model. `vote` is the classifier's answer: a
  probability of "yes", or `:fail` (a 500), `:garbage` (no
  probabilities), `:other` (a word that is neither), `{:raw, candidates}`
  or `{:hold, vote}`, which sends the test `{:held, pid}` and waits for
  `:go` from it. A function is given the request as the model is shown it
  and returns one of these. `answer` is what
  the model says when it is asked to answer, or `:fail`. The test is sent
  `{:classifier, body}` and `{:local_answer, body}` with each request's
  decoded JSON.
  """
  def local_model(vote, answer \\ "Paris.") do
    test = self()

    Req.Test.stub(Joseph.Dictation.Engines, &model(&1, test, vote, answer))
  end

  @doc """
  A stub for both engines of a dictation: Whisper says `heard`, and the
  local model is as `local_model/2` makes it. The test is sent
  `{:whisper, path}` for each Whisper pass.
  """
  def engines(heard, vote, answer \\ "Paris.") do
    test = self()

    Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
      if conn.request_path == "/inference" do
        {:ok, _body, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
        send(test, {:whisper, conn.request_path})
        Req.Test.json(conn, %{"text" => heard})
      else
        model(conn, test, vote, answer)
      end
    end)
  end

  defp model(conn, test, vote, answer) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = JSON.decode!(raw)

    if body["logprobs"] do
      send(test, {:classifier, body})
      shown = List.last(body["messages"])["content"]

      case if(is_function(vote), do: vote.(shown), else: vote) do
        {:hold, vote} ->
          send(test, {:held, self()})

          receive do
            :go -> vote(conn, vote)
          end

        vote ->
          vote(conn, vote)
      end
    else
      send(test, {:local_answer, body})

      case answer do
        :fail -> Plug.Conn.send_resp(conn, 500, "")
        text -> Req.Test.json(conn, %{"choices" => [%{"message" => %{"content" => text}}]})
      end
    end
  end

  defp vote(conn, :fail), do: Plug.Conn.send_resp(conn, 500, "")

  defp vote(conn, :garbage),
    do: Req.Test.json(conn, %{"choices" => [%{"message" => %{"content" => "yes"}}]})

  defp vote(conn, :other),
    do:
      vote(
        conn,
        {:raw,
         [%{"token" => "Maybe", "logprob" => -0.01}, %{"token" => "yes", "logprob" => -6.0}]}
      )

  defp vote(conn, {:raw, candidates}) do
    Req.Test.json(conn, %{
      "choices" => [
        %{
          "message" => %{"content" => "yes"},
          "logprobs" => %{"content" => [%{"token" => "yes", "top_logprobs" => candidates}]}
        }
      ]
    })
  end

  defp vote(conn, probability) when is_number(probability) do
    yes = max(probability, 1.0e-9)
    no = max(1 - probability, 1.0e-9)

    vote(
      conn,
      {:raw,
       [
         %{"token" => "Yes", "logprob" => :math.log(yes)},
         %{"token" => "No", "logprob" => :math.log(no)}
       ]}
    )
  end

  @doc """
  A stub for the outside services. `handler` is given the connection and
  the request's decoded JSON (or `nil` for a GET) and returns the
  connection. The test is sent `{:outside, conn, body}` first.
  """
  def outside(handler) do
    test = self()

    Req.Test.stub(Joseph.QuickAnswers.Outside, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: JSON.decode!(raw)
      send(test, {:outside, conn, body})
      handler.(conn, body)
    end)
  end

  @doc "A stub for Anthropic's API that answers with `text` in a text block after a thinking block."
  def anthropic_says(text) do
    outside(fn conn, _body ->
      Req.Test.json(conn, %{
        "stop_reason" => "end_turn",
        "content" => [
          %{"type" => "thinking", "thinking" => ""},
          %{"type" => "text", "text" => text}
        ]
      })
    end)
  end

  @doc "A stub for the weather service, with `changes` merged into a fair day's forecast."
  def weather_says(changes \\ %{}) do
    outside(fn conn, _body -> Req.Test.json(conn, Map.merge(forecast(), changes)) end)
  end

  @doc "A forecast as Open-Meteo gives it, for a place on UTC, from the day before `now` on."
  def forecast(now \\ DateTime.utc_now()) do
    today = DateTime.to_date(now)

    %{
      "utc_offset_seconds" => 0,
      "current" => %{
        "temperature_2m" => 12.6,
        "apparent_temperature" => 11.4,
        "weather_code" => 3,
        "wind_speed_10m" => 16.6
      },
      "daily" => %{
        "time" => for(ahead <- -1..2, do: Date.to_iso8601(Date.add(today, ahead))),
        "weather_code" => [95, 3, 61, 0],
        "temperature_2m_max" => [31.0, 13.3, 9.0, 20.4],
        "temperature_2m_min" => [22.0, 9.7, 4.2, 11.0],
        "precipitation_probability_max" => [100, 14, 80, 0]
      }
    }
  end
end
