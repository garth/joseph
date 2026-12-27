defmodule Joseph.QuickAnswers.ModelTest do
  use ExUnit.Case, async: false

  import Joseph.QuickHelpers

  alias Joseph.QuickAnswers.Model

  @key "sk-ant-test-0123456789abcdefghij"

  defp key_file(contents \\ @key <> "\n") do
    path = Path.join(System.tmp_dir!(), "quick-key-#{System.unique_integer([:positive])}")
    File.write!(path, contents)
    on_exit(fn -> File.rm(path) end)
    path
  end

  describe "the local model" do
    setup do
      enable_quick()
    end

    test "answers, and is sent the fixed instruction and the request alone" do
      local_model(1.0, "The capital of France is Paris.")

      assert Model.answer("What is the capital of France?") ==
               {:ok, "The capital of France is Paris."}

      assert_receive {:local_answer, body}

      assert body["messages"] == [
               %{"role" => "system", "content" => Model.system()},
               %{"role" => "user", "content" => "What is the capital of France?"}
             ]

      refute Map.has_key?(body, "tools")
    end

    test "a failure is an error" do
      local_model(1.0, :fail)
      assert Model.answer("What is the capital of France?") == {:error, :engine_failed}
    end

    test "the sentence it declines with is an error" do
      local_model(1.0, Model.declined())
      assert Model.answer("Where does Garth live?") == {:error, :declined}
      local_model(1.0, "Sorry. I can’t answer that from the lock screen, I'm afraid.")
      assert Model.answer("Where does Garth live?") == {:error, :declined}
    end
  end

  describe "Anthropic's API" do
    setup do
      enable_quick(answers: "anthropic", model: "claude-haiku-5-5", key_file: key_file())
    end

    test "answers from the text blocks, whatever comes before them" do
      anthropic_says("The capital of France is Paris.")

      assert Model.answer("What is the capital of France?") ==
               {:ok, "The capital of France is Paris."}
    end

    test "is sent the model, the fixed instruction and the request, with the key in a header" do
      anthropic_says("Paris.")
      Model.answer("What is the capital of France?")
      assert_receive {:outside, conn, body}

      assert conn.method == "POST"
      assert conn.host == "api.anthropic.com"
      assert conn.request_path == "/v1/messages"
      assert Plug.Conn.get_req_header(conn, "x-api-key") == [@key]
      assert [_version] = Plug.Conn.get_req_header(conn, "anthropic-version")

      assert body == %{
               "model" => "claude-haiku-5-5",
               "max_tokens" => 1024,
               "output_config" => %{"effort" => "low"},
               "system" => Model.system(),
               "messages" => [%{"role" => "user", "content" => "What is the capital of France?"}]
             }
    end

    test "a redirect is not followed, so the key and the words go to no other host" do
      outside(fn conn, _ ->
        if conn.host == "api.anthropic.com" do
          conn
          |> Plug.Conn.put_resp_header("location", "https://elsewhere.test/v1/messages")
          |> Plug.Conn.send_resp(307, "")
        else
          Req.Test.json(conn, %{"stop_reason" => "end_turn", "content" => []})
        end
      end)

      assert Model.answer("What is the capital of France?") == {:error, :engine_failed}
      assert_receive {:outside, %{host: "api.anthropic.com"}, _body}
      refute_receive {:outside, _conn, _body}, 50
    end

    test "a refusal, an answer cut short and an error are errors" do
      outside(fn conn, _ ->
        Req.Test.json(conn, %{"stop_reason" => "refusal", "content" => []})
      end)

      assert Model.answer("What is the capital of France?") == {:error, :refused}

      outside(fn conn, _ ->
        Req.Test.json(conn, %{
          "stop_reason" => "max_tokens",
          "content" => [%{"type" => "text", "text" => "The"}]
        })
      end)

      assert Model.answer("What is the capital of France?") == {:error, :cut_short}

      outside(fn conn, _ ->
        conn |> Plug.Conn.put_status(529) |> Req.Test.json(%{"type" => "error"})
      end)

      assert Model.answer("What is the capital of France?") == {:error, :engine_failed}

      outside(fn conn, _ -> Req.Test.transport_error(conn, :timeout) end)
      assert Model.answer("What is the capital of France?") == {:error, :timeout}

      outside(fn conn, _ -> Req.Test.transport_error(conn, :econnrefused) end)
      assert Model.answer("What is the capital of France?") == {:error, :engine_down}
    end

    test "an answer with no text is an error" do
      outside(fn conn, _ ->
        Req.Test.json(conn, %{
          "stop_reason" => "end_turn",
          "content" => [%{"type" => "thinking", "thinking" => "hm"}]
        })
      end)

      assert Model.answer("What is the capital of France?") == {:error, :empty}
    end

    test "asks nobody without a key" do
      outside(fn _conn, _ -> flunk("asked without a key") end)

      enable_quick(answers: "anthropic", key_file: nil)
      assert Model.answer("What is the capital of France?") == {:error, :no_key}

      enable_quick(answers: "anthropic", key_file: "/nonexistent/key")
      assert Model.answer("What is the capital of France?") == {:error, :no_key}

      enable_quick(answers: "anthropic", key_file: key_file("  \n"))
      assert Model.answer("What is the capital of France?") == {:error, :no_key}
    end

    test "the key is in no log line and no error" do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          outside(fn conn, _ ->
            conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{"error" => "bad key"})
          end)

          assert Model.answer("What is the capital of France?") == {:error, :engine_failed}
          outside(fn conn, _ -> Req.Test.transport_error(conn, :econnrefused) end)
          assert Model.answer("What is the capital of France?") == {:error, :engine_down}
          anthropic_says("Paris.")
          assert Model.answer("Who wrote Hamlet?") == {:ok, "Paris."}
        end)

      refute log =~ @key
      refute log =~ "sk-ant"
    end
  end

  describe "clean/1" do
    test "takes out markup and control characters and makes one line" do
      assert Model.clean("**Paris** is the\n`capital`\u0000 of <b>France</b>.\u200B") ==
               {:ok, "Paris is the capital of bFrance/b."}
    end

    test "cuts a long answer at the end of a sentence" do
      long = "Paris is the capital. " <> String.duplicate("It is a city in France. ", 30)
      assert {:ok, answer} = Model.clean(long)
      assert String.length(answer) <= 320
      assert String.ends_with?(answer, "France.")
    end

    test "an answer that is empty or cannot be cut is an error" do
      assert Model.clean("  \n ") == {:error, :empty}
      assert Model.clean("***") == {:error, :empty}
      assert Model.clean(String.duplicate("word ", 200)) == {:error, :cut_short}
    end
  end
end
