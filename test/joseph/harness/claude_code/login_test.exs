defmodule Joseph.Harness.ClaudeCode.LoginTest do
  # The folder of Claude Code's sign-in is given to every sandboxed task
  # to write to, so these say which folders and which files are taken.
  # Every sign-in here is invented, and every folder is the test's own,
  # the user's home included. Not async: the folders are application
  # config. The folder of Codex's sign-in is checked by the same code.
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Joseph.Harness.ClaudeCode
  alias Joseph.Harness.ClaudeCode.Login
  alias Joseph.Harness.Codex

  @token "invented-access-token-NEVER-IN-THE-LOG"
  @sign_in Jason.encode!(%{"claudeAiOauth" => %{"accessToken" => @token}})

  setup do
    dir = Path.join(System.tmp_dir!(), "joseph-login-#{System.unique_integer([:positive])}")
    home = Path.join(dir, "home")
    login = Path.join(dir, "login")
    File.mkdir_p!(Path.join(home, ".claude"))
    private!(login)
    File.write!(Login.file(login), @sign_in)

    Application.put_env(:joseph, Joseph.Sandbox, user_home: home)
    Application.put_env(:joseph, :claude_login_dir, login)

    on_exit(fn ->
      Application.delete_env(:joseph, Joseph.Sandbox)
      Application.delete_env(:joseph, :claude_login_dir)
      File.rm_rf!(dir)
    end)

    %{dir: dir, home: home, login: login}
  end

  # A folder for the user alone, whatever the umask is.
  defp private!(folder) do
    File.mkdir_p!(folder)
    File.chmod!(folder, 0o700)
    folder
  end

  # What a sandboxed start is told of the folder now set, with what the
  # log said.
  defp needs do
    {result, log} = with_log(fn -> ClaudeCode.sandbox_needs() end)
    refute log =~ @token
    {result, log}
  end

  defp use_folder(folder), do: Application.put_env(:joseph, :claude_login_dir, folder)

  describe "the folder" do
    test "that is private and holds a sign-in is given to write to", %{login: login} do
      assert {{:ok, %{write: [^login]}}, ""} = needs()
      assert Login.check(login) == {:ok, login}
    end

    test "that its group or others can reach is refused", %{login: login} do
      for mode <- [0o755, 0o750, 0o701, 0o770, 0o707] do
        File.chmod!(login, mode)
        assert Login.folder(login) == {:error, :open_to_others}
        assert {{:error, :no_claude_login}, log} = needs()
        assert log =~ "closed to them (mode 0700)"
      end

      File.chmod!(login, 0o700)
      assert {{:ok, _needs}, ""} = needs()
    end

    test "that is Claude Code's own, or the user's home, is refused", %{dir: dir, home: home} do
      claude = Path.join(home, ".claude")
      File.chmod!(claude, 0o700)
      File.write!(Login.file(claude), @sign_in)
      File.write!(Login.file(private!(Path.join(claude, "login"))), @sign_in)

      for folder <- [claude, Path.join(claude, "login")] do
        assert Login.folder(folder) == {:error, :claude_folder}
        use_folder(folder)
        assert {{:error, :no_claude_login}, log} = needs()
        assert log =~ "Claude Code's own folder"
      end

      # The home itself, and a folder the home is in.
      for folder <- [home, dir] do
        File.chmod!(folder, 0o700)
        File.write!(Login.file(folder), @sign_in)
        assert Login.folder(folder) == {:error, :home}
        use_folder(folder)
        assert {{:error, :no_claude_login}, _log} = needs()
      end
    end

    test "that Claude Code is told to keep everything in is refused", %{dir: dir} do
      config = private!(Path.join(dir, "claude-config"))
      File.write!(Login.file(config), @sign_in)
      assert {:ok, ^config} = Login.folder(config)

      Application.put_env(:joseph, :claude_config_dir, config)
      on_exit(fn -> Application.delete_env(:joseph, :claude_config_dir) end)
      assert Login.folder(config) == {:error, :claude_folder}
    end

    test "that is a link, or is not given whole, is refused", %{dir: dir, login: login} do
      link = Path.join(dir, "link")
      File.ln_s!(login, link)
      assert Login.folder(link) == {:error, :link}
      assert Login.folder(link <> "/") == {:error, :link}

      use_folder(link)
      assert {{:error, :no_claude_login}, log} = needs()
      assert log =~ "symbolic link"

      for path <- ["login", "./login", Path.join(dir, "home/../login"), Path.join(dir, "./login")] do
        assert Login.folder(path) == {:error, :not_absolute}
      end

      assert Login.folder(Path.join(dir, "none")) == {:error, :no_folder}
      assert Login.folder(Login.file(login)) == {:error, :not_a_folder}

      # Reached through a link higher up, it is still judged by where it is.
      File.ln_s!(Path.join(dir, "home"), Path.join(dir, "elsewhere"))
      inside = private!(Path.join(dir, "home/.claude/login"))
      assert Login.folder(inside) == {:error, :claude_folder}
      assert Login.folder(Path.join(dir, "elsewhere/.claude/login")) == {:error, :claude_folder}
    end

    test "that somebody else could put another folder in place of is refused", %{dir: dir} do
      above = Path.join(dir, "above")
      login = private!(Path.join(above, "login"))
      File.write!(Login.file(login), @sign_in)

      for mode <- [0o770, 0o707, 0o722] do
        File.chmod!(above, mode)
        assert Login.folder(login) == {:error, :replaceable}
      end

      use_folder(login)
      assert {{:error, :no_claude_login}, log} = needs()
      assert log =~ "somebody else could put another folder in its place"

      # The same behind a link: the folder the link is in counts, and so
      # does the one it leads to.
      File.ln_s!(above, Path.join(dir, "way"))
      assert Login.folder(Path.join(dir, "way/login")) == {:error, :replaceable}

      # With the sticky bit nobody else can rename what is the user's.
      for mode <- ~w(1777 0755 0700) do
        {_, 0} = System.cmd("chmod", [mode, above])
        assert Login.folder(login) == {:ok, login}
      end

      # What is used from here on is the folder that was checked, by the
      # path it really has.
      assert Login.folder(Path.join(dir, "way/login")) ==
               {:ok, Joseph.Workspaces.Git.Dirs.real(login)}
    end

    test "that is one of the server's own, or inside one or around one, is refused" do
      for key <- [:runtime, :files, :uploads, :config, :vault, :sandboxes, :workspaces, :scratch] do
        root = Joseph.Paths.get(key)
        made? = not File.exists?(root)
        inside = private!(Path.join(root, "login-#{System.unique_integer([:positive])}"))

        on_exit(fn ->
          File.rm_rf!(inside)
          if made?, do: File.rm_rf!(root)
        end)

        assert Login.folder(inside) == {:error, {:server_folder, key}}

        use_folder(inside)
        File.write!(Login.file(inside), @sign_in)
        assert {{:error, :no_claude_login}, log} = needs()
        assert log =~ "inside the server's"
      end

      # A folder that holds the server's folders: the one the tests keep
      # them in.
      around = Path.join(System.tmp_dir!(), "joseph-test")
      mode = File.stat!(around).mode
      File.chmod!(around, 0o700)
      on_exit(fn -> File.chmod!(around, mode) end)
      assert {:error, {:server_folder, _key}} = Login.folder(around)
    end

    test "may be inside the database's folder, and may not be it or hold it",
         %{dir: dir, login: login} do
      repo = Application.get_env(:joseph, Joseph.Repo)
      on_exit(fn -> Application.put_env(:joseph, Joseph.Repo, repo) end)
      File.chmod!(dir, 0o700)
      data = private!(Path.join(dir, "data"))

      # The database is beside the folder, as when one folder holds both.
      database = Keyword.put(repo, :database, Path.join(dir, "joseph.db"))
      Application.put_env(:joseph, Joseph.Repo, database)
      assert {:ok, ^login} = Login.folder(login)

      database = Keyword.put(repo, :database, Path.join(data, "joseph.db"))
      Application.put_env(:joseph, Joseph.Repo, database)
      assert Login.folder(data) == {:error, {:server_folder, :database}}

      database = Keyword.put(repo, :database, Path.join(login, "data/joseph.db"))
      Application.put_env(:joseph, Joseph.Repo, database)
      assert Login.folder(login) == {:error, {:server_folder, :database}}
      assert {{:error, :no_claude_login}, log} = needs()
      assert log =~ "the database's folder"
    end
  end

  describe "the sign-in in the folder" do
    test "has to be one Claude Code can use", %{login: login} do
      file = Login.file(login)

      for {text, reason, words} <- [
            {"{}", :no_sign_in, "holds no sign-in"},
            {~s({"claudeAiOauth":{}}), :no_sign_in, "holds no sign-in"},
            {~s({"claudeAiOauth":{"accessToken":""}}), :no_sign_in, "holds no sign-in"},
            {~s({"claudeAiOauth":{"accessToken":7}}), :no_sign_in, "holds no sign-in"},
            {~s(["claudeAiOauth"]), :no_sign_in, "holds no sign-in"},
            {"", :not_json, "is not JSON"},
            {~s({"claudeAiOauth": ), :not_json, "is not JSON"}
          ] do
        File.write!(file, text)
        assert Login.sign_in(login) == {:error, reason}
        assert {{:error, :no_claude_login}, log} = needs()
        assert log =~ words
      end

      File.rm!(file)
      assert Login.sign_in(login) == {:error, :no_file}
      assert {{:error, :no_claude_login}, log} = needs()
      assert log =~ ".credentials.json is not in it"
    end

    test "is taken as Claude Code leaves it when it renews it", %{login: login} do
      # A new file, renamed over the old one, that others may read.
      new = Login.file(login) <> ".new"
      File.write!(new, @sign_in)
      File.chmod!(new, 0o644)
      File.rename!(new, Login.file(login))

      assert {{:ok, %{write: [^login]}}, ""} = needs()
    end

    test "is refused when its group or others can write it", %{login: login} do
      for mode <- [0o660, 0o606, 0o666] do
        File.chmod!(Login.file(login), mode)
        assert Login.sign_in(login) == {:error, :file_open_to_writing}
        assert {{:error, :no_claude_login}, log} = needs()
        assert log =~ "can be written by its group or by other users"
      end
    end

    test "is refused when it holds more than a mebibyte", %{login: login} do
      padding = String.duplicate("A", 1_048_577)
      sign_in = %{"claudeAiOauth" => %{"accessToken" => @token}, "padding" => padding}
      File.write!(Login.file(login), Jason.encode!(sign_in))

      assert Login.sign_in(login) == {:error, :too_large}
      assert {{:error, :no_claude_login}, log} = needs()
      assert log =~ "holds more than 1048576 bytes"
    end

    test "is not read through a link, a second name or a FIFO", %{dir: dir, login: login} do
      file = Login.file(login)
      elsewhere = Path.join(dir, "elsewhere.json")
      File.rename!(file, elsewhere)

      File.ln_s!(elsewhere, file)
      assert Login.read(login) == {:error, :refused}
      assert {{:error, :no_claude_login}, log} = needs()
      assert log =~ "a link is not followed"

      # Another name for a file somewhere else looks like any other file.
      File.rm!(file)
      File.ln!(elsewhere, file)
      assert Login.read(login) == {:error, :refused}
      assert {{:error, :no_claude_login}, _log} = needs()

      # A read of a FIFO with no writer would wait for ever.
      File.rm!(file)
      {_, 0} = System.cmd("mkfifo", [file])
      task = Task.async(fn -> Login.read(login) end)
      assert Task.await(task, 2_000) == {:error, :refused}
      assert {{:error, :no_claude_login}, _log} = needs()
    end

    test "put there between the look and the read is not read", %{dir: dir, login: login} do
      # What a task could leave in the file's place once the server has
      # looked at it: a link to a file of the user's.
      elsewhere = Path.join(dir, "elsewhere.json")
      File.write!(elsewhere, @sign_in)

      Process.put({Login, :before_open}, fn path ->
        File.rm!(path)
        File.ln_s!(elsewhere, path)
      end)

      assert Login.read(login) == {:error, :refused}
      assert File.read_link!(Login.file(login)) == elsewhere

      File.rm!(Login.file(login))
      File.write!(Login.file(login), @sign_in)
      assert {{:error, :no_claude_login}, log} = needs()
      assert log =~ "a link is not followed"
    end
  end

  describe "the folder of Codex's sign-in" do
    setup %{dir: dir, home: home} do
      codex = private!(Path.join(dir, "codex-login"))
      File.write!(Path.join(codex, "auth.json"), ~s({"OPENAI_API_KEY":"#{@token}"}))
      Application.put_env(:joseph, Codex, home: Path.join(dir, "codex-home"))
      File.mkdir_p!(Path.join(home, ".codex"))

      on_exit(fn ->
        Application.delete_env(:joseph, :codex_login_dir)
        Application.delete_env(:joseph, Codex)
      end)

      %{codex: codex}
    end

    defp codex_needs(folder) do
      Application.put_env(:joseph, :codex_login_dir, folder)
      {result, log} = with_log(fn -> Codex.sandbox_needs() end)
      refute log =~ @token
      {result, log}
    end

    test "that is private and holds a sign-in is given to write to", %{codex: codex} do
      assert {{:ok, needs}, ""} = codex_needs(codex)
      assert inspect(needs) =~ codex
      assert Login.check_codex(codex) == {:ok, codex}
    end

    test "is refused when it is open to others, or a link", %{dir: dir, codex: codex} do
      File.ln_s!(codex, Path.join(dir, "codex-link"))
      assert {{:error, :no_codex_login}, log} = codex_needs(Path.join(dir, "codex-link"))
      assert log =~ "symbolic link"

      File.chmod!(codex, 0o750)
      assert {{:error, :no_codex_login}, log} = codex_needs(codex)
      assert log =~ "JOSEPH_CODEX_LOGIN_DIR"
      assert log =~ "closed to them (mode 0700)"
    end

    test "is refused when it is Codex's own folder or Claude Code's sign-in",
         %{dir: dir, home: home, login: login} do
      own = Path.join(home, ".codex")
      configured = Path.join(dir, "codex-home")

      for {folder, words} <- [
            {own, "Codex's own folder"},
            {Path.join(own, "login"), "Codex's own folder"},
            {configured, "Codex's own folder"},
            {login, "the other agent's sign-in"},
            {Path.join(login, "codex"), "the other agent's sign-in"}
          ] do
        File.write!(Path.join(private!(folder), "auth.json"), "{}")
        assert {{:error, :no_codex_login}, log} = codex_needs(folder)
        assert log =~ words
      end

      # The same the other way round: Claude Code's sign-in is not given
      # from Codex's folders.
      for {folder, reason} <- [{own, :codex_folder}, {login, :other_sign_in}] do
        Application.put_env(:joseph, :codex_login_dir, login)
        assert Login.folder(folder) == {:error, reason}
      end
    end

    test "has to hold a JSON object in a plain auth.json", %{dir: dir, codex: codex} do
      file = Path.join(codex, "auth.json")

      for text <- ["", "not JSON", "[]", ~s("#{@token}")] do
        File.write!(file, text)
        assert {{:error, :no_codex_login}, log} = codex_needs(codex)
        assert log =~ "is not JSON"
      end

      File.rm!(file)
      assert {{:error, :no_codex_login}, log} = codex_needs(codex)
      assert log =~ "auth.json is not in it"

      File.write!(Path.join(dir, "elsewhere.json"), "{}")
      File.ln_s!(Path.join(dir, "elsewhere.json"), file)
      assert {{:error, :no_codex_login}, log} = codex_needs(codex)
      assert log =~ "a link is not followed"
    end
  end

  test "a sign-in of Claude Code's with a name twice is refused", %{login: login} do
    for text <- [
          ~s({"claudeAiOauth":{"accessToken":"#{@token}"},"claudeAiOauth":{}}),
          ~s({"claudeAiOauth":{"accessToken":"#{@token}","accessToken":""}})
        ] do
      File.write!(Login.file(login), text)
      assert Login.sign_in(login) == {:error, :repeated_name}
      assert Login.explain(:repeated_name) =~ "the same name twice"
    end
  end

  describe "Codex's auth.json" do
    setup %{dir: dir} do
      codex = private!(Path.join(dir, "codex-login"))
      Application.put_env(:joseph, Codex, home: Path.join(dir, "codex-home"))
      Application.put_env(:joseph, :codex_login_dir, codex)

      on_exit(fn ->
        for key <- [:codex_login_dir, Codex], do: Application.delete_env(:joseph, key)
      end)

      %{codex: codex}
    end

    # An ID token as Codex takes it: three parts, the middle one an object.
    # Claims given as text go in as they are.
    defp id_token(claims \\ %{"sub" => "invented"}) do
      "#{jwt_part(%{"alg" => "none"})}.#{jwt_part(claims)}.c2lnbmF0dXJl"
    end

    defp jwt_part(text) when is_binary(text), do: Base.url_encode64(text, padding: false)
    defp jwt_part(value), do: jwt_part(Jason.encode!(value))

    # The time of the last refresh as Codex writes it.
    @refreshed "2026-12-30T09:15:42.123456789Z"

    # An invented Ed25519 key in PKCS#8, as Codex keeps an agent's private
    # key: alone (version 1) or with its public key (version 2).
    defp private_key(version \\ 2, public \\ nil) do
      {own, key} = :crypto.generate_key(:eddsa, :ed25519)
      algorithm = <<0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70>>
      secret = <<0x04, 0x22, 0x04, 0x20>> <> key

      der =
        case version do
          1 ->
            <<0x30, 0x2E, 0x02, 0x01, 0x00>> <> algorithm <> secret

          2 ->
            <<0x30, 0x51, 0x02, 0x01, 0x01>> <>
              algorithm <> secret <> <<0x81, 0x21, 0x00>> <> (public || own)
        end

      Base.encode64(der)
    end

    # An agent identity as a JWT, as Codex reads it before it checks the
    # signature with ChatGPT's keys.
    defp agent_jwt(changes \\ %{}, header \\ %{"alg" => "RS256", "kid" => "invented"}) do
      claims =
        Map.merge(
          %{
            "iss" => "https://chatgpt.com/codex-backend/agent-identity",
            "aud" => "codex-app-server",
            "iat" => System.os_time(:second),
            "exp" => System.os_time(:second) + 3600,
            "agent_runtime_id" => "x",
            "agent_private_key" => private_key(),
            "account_id" => "x",
            "chatgpt_user_id" => "x",
            "email" => nil,
            "plan_type" => "x",
            "chatgpt_account_is_fedramp" => false
          },
          changes
        )

      "#{jwt_part(header)}.#{jwt_part(claims)}.c2lnbmF0dXJl"
    end

    defp tokens(changes \\ %{}) do
      Map.merge(
        %{"id_token" => id_token(), "access_token" => @token, "refresh_token" => "rt-invented"},
        changes
      )
    end

    defp access_keys(changes \\ %{}),
      do: Map.merge(%{"access_key_id" => "x", "secret_access_key" => @token}, changes)

    defp agent(changes \\ %{}) do
      Map.merge(
        %{
          "agent_runtime_id" => "x",
          "agent_private_key" => private_key(),
          "account_id" => "x",
          "chatgpt_user_id" => "x",
          "plan_type" => "x",
          "chatgpt_account_is_fedramp" => false
        },
        changes
      )
    end

    defp check(codex, auth) do
      text = if is_binary(auth), do: auth, else: Jason.encode!(auth)
      File.write!(Path.join(codex, "auth.json"), text)
      {result, log} = with_log(fn -> Login.check_codex(codex) end)
      refute log =~ @token
      refute log =~ "invented"
      {result, log}
    end

    test "is taken in each form Codex signs in with", %{codex: codex} do
      for auth <- [
            %{
              "auth_mode" => "chatgpt",
              "OPENAI_API_KEY" => nil,
              "tokens" => tokens(),
              "last_refresh" => @refreshed
            },
            %{
              "tokens" => tokens(%{"account_id" => "x"}),
              "last_refresh" => "2026-01-01T00:00:00Z"
            },
            %{
              "auth_mode" => "chatgptAuthTokens",
              "tokens" => tokens(%{"refresh_token" => ""}),
              "last_refresh" => @refreshed
            },
            %{"OPENAI_API_KEY" => @token},
            %{"auth_mode" => "apikey", "OPENAI_API_KEY" => @token},
            %{"OPENAI_API_KEY" => @token, "tokens" => tokens()},
            %{
              "auth_mode" => "chatgpt",
              "OPENAI_API_KEY" => "",
              "tokens" => tokens(),
              "last_refresh" => @refreshed
            },
            %{"auth_mode" => "personalAccessToken", "personal_access_token" => @token},
            %{"auth_mode" => "agentIdentity", "agent_identity" => agent_jwt()},
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" =>
                agent_jwt(%{
                  "email" => "x@example.com",
                  "exp" => System.os_time(:second) - 30,
                  "agent_private_key" => private_key(1)
                })
            },
            %{"auth_mode" => "agentIdentity", "agent_identity" => agent()},
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" => agent(%{"agent_private_key" => private_key(1)})
            },
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" => agent(%{"email" => "x@example.com", "task_id" => nil})
            },
            %{
              "tokens" => tokens(%{"account_id" => nil, "login_owner_id" => nil}),
              "last_refresh" => @refreshed
            },
            %{"bedrock_api_key" => %{"api_key" => @token, "region" => "x"}},
            %{"bedrock_access_keys" => access_keys()},
            %{"bedrock_access_keys" => access_keys(%{"session_token" => nil})},
            %{"bedrock_access_keys" => access_keys(%{"session_token" => @token})},
            %{"OPENAI_API_KEY" => @token, "a_later_key" => 1},
            # The times Codex reads, as it writes them or by hand.
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "2026-01-01 00:00:00+02:00"},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "2026-01-01t00:00:00.5z"},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "2026-01-01T00:00:00-0500"},
            # Codex signs in with the API key here, and only reads the rest
            # into its types.
            %{"OPENAI_API_KEY" => @token, "tokens" => tokens(%{"access_token" => ""})},
            %{"OPENAI_API_KEY" => @token, "agent_identity" => agent(%{"agent_runtime_id" => ""})},
            %{"auth_mode" => "apikey", "OPENAI_API_KEY" => @token, "personal_access_token" => ""},
            %{
              "tokens" => tokens(),
              "OPENAI_API_KEY" => nil,
              "personal_access_token" => nil,
              "last_refresh" => @refreshed
            },
            # Codex reads only the first three parts of an ID token.
            %{
              "tokens" => tokens(%{"id_token" => id_token() <> ".more"}),
              "last_refresh" => @refreshed
            },
            %{
              "tokens" =>
                tokens(%{
                  "id_token" =>
                    id_token(%{
                      "email" => "x@example.com",
                      "https://api.openai.com/profile" => %{"email" => nil},
                      "https://api.openai.com/auth" => %{
                        "chatgpt_plan_type" => "x",
                        "user_id" => "x",
                        "chatgpt_account_is_fedramp" => true
                      }
                    }),
                  "oauth_provenance" => %{"issuer" => "x", "client_id" => "x"}
                }),
              "last_refresh" => @refreshed
            }
          ] do
        assert {{:ok, ^codex}, ""} = check(codex, auth)
      end
    end

    test "is refused in a form Codex cannot start with", %{codex: codex} do
      # ChatGPT's tokens are refused without the time of their last refresh,
      # so each form below has one unless it says otherwise, and is refused
      # for what it shows.
      for auth <- [
            %{},
            # Codex gives out ChatGPT's tokens only with that time.
            %{"tokens" => tokens(), "last_refresh" => nil},
            %{"auth_mode" => "chatgpt", "tokens" => tokens(), "last_refresh" => nil},
            %{"auth_mode" => "chatgptAuthTokens", "tokens" => tokens(), "last_refresh" => nil},
            # Codex reads the time into a time, with its offset, or refuses
            # the file.
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "x"},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => ""},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "2026-01-01"},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "2026-01-01T00:00:00"},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "2026-01-01T00:00Z"},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "2026-01-01T00:00:00,5Z"},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "2026-13-01T00:00:00Z"},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "2026-02-30T00:00:00Z"},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "2026-01-01T00:00:00Z later"},
            %{"OPENAI_API_KEY" => @token, "last_refresh" => "20260101T000000Z"},
            # An ID token's claims are read as Codex reads them: base64url
            # without padding, and no claim Codex reads twice.
            %{
              "tokens" =>
                tokens(%{"id_token" => id_token(~s({"email":42,"email":"x@example.com"}))})
            },
            %{
              "tokens" =>
                tokens(%{
                  "id_token" =>
                    id_token(~s({"https://api.openai.com/auth":{"user_id":"x","user_id":"y"}}))
                })
            },
            %{
              "tokens" =>
                tokens(%{
                  "id_token" => String.replace(id_token(%{"sub" => "x"}), ".c2ln", "==.c2ln")
                })
            },
            # An agent identity as a JWT: exactly three parts, RS256 with a
            # key ID, the claims Codex checks and a private key it can use.
            %{"auth_mode" => "agentIdentity", "agent_identity" => @token},
            %{"auth_mode" => "agentIdentity", "agent_identity" => agent_jwt() <> ".more"},
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" => agent_jwt(%{}, %{"alg" => "none", "kid" => "x"})
            },
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" => agent_jwt(%{}, %{"alg" => "RS256"})
            },
            %{"auth_mode" => "agentIdentity", "agent_identity" => agent_jwt(%{"iss" => "x"})},
            %{"auth_mode" => "agentIdentity", "agent_identity" => agent_jwt(%{"aud" => ["x"]})},
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" => agent_jwt(%{"exp" => System.os_time(:second) - 120})
            },
            %{"auth_mode" => "agentIdentity", "agent_identity" => agent_jwt(%{"iat" => 1.5})},
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" => agent_jwt(%{"chatgpt_account_is_fedramp" => nil})
            },
            %{"auth_mode" => "agentIdentity", "agent_identity" => agent_jwt(%{"email" => 42})},
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" => agent_jwt(%{"plan_type" => nil})
            },
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" => agent_jwt(%{"agent_private_key" => @token})
            },
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" =>
                "#{jwt_part(%{"alg" => "RS256", "kid" => "x"})}." <>
                  jwt_part(
                    ~s({"iss":"x","iss":"https://chatgpt.com/codex-backend/agent-identity"})
                  ) <>
                  ".c2lnbmF0dXJl"
            },
            # An agent's private key is an Ed25519 key in PKCS#8, in
            # base64 with its padding, with its own public key if any.
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" => agent(%{"agent_private_key" => "aW52ZW50ZWQ="})
            },
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" =>
                agent(%{"agent_private_key" => String.trim_trailing(private_key(2), "=")})
            },
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" =>
                agent(%{"agent_private_key" => private_key(2, :binary.copy(<<7>>, 32))})
            },
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" =>
                agent(%{
                  "agent_private_key" =>
                    private_key(1)
                    |> Base.decode64!()
                    |> String.replace(<<0x2B, 0x65, 0x70>>, <<0x2B, 0x65, 0x71>>)
                    |> Base.encode64()
                })
            },
            %{"invented" => @token},
            %{"tokens" => 42},
            %{"tokens" => %{}},
            %{"tokens" => nil},
            %{"tokens" => tokens(%{"id_token" => @token})},
            %{"tokens" => tokens(%{"id_token" => "a.b.c"})},
            %{"tokens" => tokens(%{"id_token" => id_token(["invented"])})},
            %{"tokens" => tokens(%{"access_token" => ""})},
            %{"tokens" => tokens(%{"refresh_token" => nil})},
            %{"tokens" => Map.delete(tokens(), "refresh_token")},
            %{"OPENAI_API_KEY" => 42},
            %{"OPENAI_API_KEY" => ""},
            %{"auth_mode" => "apikey", "tokens" => tokens()},
            %{"auth_mode" => "chatgpt", "OPENAI_API_KEY" => @token},
            %{"auth_mode" => "an unknown one", "OPENAI_API_KEY" => @token},
            %{"OPENAI_API_KEY" => @token, "tokens" => 42},
            # Without auth_mode, Codex takes the first kind that is there,
            # even an empty one, in its own order.
            %{"personal_access_token" => "", "OPENAI_API_KEY" => @token},
            %{"OPENAI_API_KEY" => "", "tokens" => tokens()},
            %{
              "bedrock_api_key" => %{"api_key" => "", "region" => "x"},
              "OPENAI_API_KEY" => @token
            },
            %{"agent_identity" => @token},
            # Codex reads the whole file into its types, whichever kind it
            # signs in with.
            %{"OPENAI_API_KEY" => @token, "last_refresh" => 42},
            %{"OPENAI_API_KEY" => @token, "tokens" => tokens(%{"oauth_provenance" => "x"})},
            %{"OPENAI_API_KEY" => @token, "tokens" => tokens(%{"oauth_provenance" => %{}})},
            %{"OPENAI_API_KEY" => @token, "agent_identity" => 42},
            %{"tokens" => tokens(%{"id_token" => id_token(%{"email" => 42})})},
            %{
              "tokens" =>
                tokens(%{"id_token" => id_token(%{"https://api.openai.com/profile" => 42})})
            },
            %{
              "tokens" =>
                tokens(%{
                  "id_token" =>
                    id_token(%{
                      "https://api.openai.com/auth" => %{"chatgpt_account_is_fedramp" => nil}
                    })
                })
            },
            %{
              "tokens" =>
                tokens(%{
                  "id_token" => id_token(%{"https://api.openai.com/auth" => %{"user_id" => 1}})
                })
            },
            # Codex counts an agent identity of nothing but spaces as none.
            %{"auth_mode" => "agentIdentity", "agent_identity" => " \n"},
            %{
              "auth_mode" => "agentIdentity",
              "agent_identity" => agent(%{"agent_private_key" => " "})
            }
          ],
          auth = Map.put_new(auth, "last_refresh", @refreshed) do
        assert {{:error, :no_codex_login}, log} = check(codex, auth)
        assert log =~ "auth.json in it is not a sign-in Codex can use"
        assert log =~ "codex login"
      end
    end

    test "is refused when a kind of sign-in lacks what Codex requires of it", %{codex: codex} do
      lacking = fn fields ->
        for {name, _value} <- fields, value <- [:none, nil, 42] do
          if value == :none, do: Map.delete(fields, name), else: Map.put(fields, name, value)
        end
      end

      bedrock = %{"api_key" => @token, "region" => "x"}

      kinds = [
        {"bedrockAccessKeys", "bedrock_access_keys", access_keys(),
         [%{"invented" => @token}, %{}, "", [], @token] ++
           lacking.(access_keys()) ++
           [
             access_keys(%{"access_key_id" => ""}),
             access_keys(%{"secret_access_key" => ""}),
             access_keys(%{"session_token" => 42})
           ]},
        {"bedrockApiKey", "bedrock_api_key", bedrock,
         [%{"invented" => @token}, %{}, "", @token] ++
           lacking.(bedrock) ++ [%{bedrock | "api_key" => ""}, %{bedrock | "region" => ""}]},
        {"agentIdentity", "agent_identity", agent(),
         [%{"invented" => @token}, %{}, 42] ++
           lacking.(agent()) ++
           [
             agent(%{"agent_runtime_id" => ""}),
             agent(%{"agent_private_key" => ""}),
             agent(%{"chatgpt_account_is_fedramp" => "false"}),
             agent(%{"email" => 42}),
             agent(%{"task_id" => 42})
           ]},
        {"chatgpt", "tokens", tokens(),
         ["", [], %{"invented" => @token}] ++
           lacking.(tokens()) ++
           [
             tokens(%{"account_id" => 42}),
             tokens(%{"login_owner_id" => 42}),
             tokens(%{"id_token" => String.replace(id_token(), ~r/\A[^.]+/, "")}),
             tokens(%{"id_token" => String.replace(id_token(), ~r/[^.]+\z/, "")})
           ]}
      ]

      # Each kind is taken whole, in the forms that follow, so that what
      # refuses the forms below is what they lack. Without `auth_mode`,
      # Codex does not sign in with an agent identity.
      for {mode, kind, whole, _values} <- kinds,
          auth <-
            [
              %{"auth_mode" => mode, kind => whole},
              %{kind => whole, "OPENAI_API_KEY" => @token}
            ] ++ if(kind == "agent_identity", do: [], else: [%{kind => whole}]) do
        auth = Map.put(auth, "last_refresh", @refreshed)
        assert {{:ok, ^codex}, ""} = check(codex, auth)
      end

      for {mode, kind, _whole, values} <- kinds,
          value <- values,
          # Beside a sign-in that is whole it is no better when the value
          # is in the wrong shape, as Codex reads the file as one, or when
          # Codex takes this kind ahead of the API key.
          auth <-
            [%{kind => value}, %{"auth_mode" => mode, kind => value}] ++
              if(wrong_shape?(value) or kind in ~w(bedrock_api_key bedrock_access_keys),
                do: [%{kind => value, "OPENAI_API_KEY" => @token}],
                else: []
              ),
          # A kind with null is one that is not there.
          value != nil,
          auth = Map.put(auth, "last_refresh", @refreshed) do
        assert {{:error, :no_codex_login}, log} = check(codex, auth)
        assert log =~ "auth.json in it is not a sign-in Codex can use"
      end
    end

    # Whether a value in the test above is in a shape Codex cannot read, and
    # not only empty.
    defp wrong_shape?(value) do
      not is_map(value) or
        Enum.all?(value, fn {_name, field} -> field != "" end)
    end

    test "is refused with a name twice, whichever of the two would do", %{codex: codex} do
      for text <- [
            ~s({"OPENAI_API_KEY":"#{@token}","OPENAI_API_KEY":null}),
            ~s({"OPENAI_API_KEY":null,"OPENAI_API_KEY":"#{@token}"}),
            ~s({"bedrock_api_key":{"api_key":"#{@token}","region":"x","region":"y"}})
          ] do
        assert {{:error, :no_codex_login}, log} = check(codex, text)
        assert log =~ "the same name twice"
      end
    end
  end

  describe "with no folder for the sign-in" do
    setup %{dir: dir} do
      Application.delete_env(:joseph, :claude_login_dir)
      token_file = Path.join(dir, "claude-token")
      File.write!(token_file, "invented-token\n")
      settings = Application.get_env(:joseph, Joseph.Sandbox)
      Application.put_env(:joseph, Joseph.Sandbox, [claude_token_file: token_file] ++ settings)
      :ok
    end

    test "the token from the file is the sign-in, and no folder is given" do
      assert {{:ok, given}, ""} = needs()
      refute Map.has_key?(given, :write)
    end

    test "a folder that is refused is not passed over for the token", %{login: login} do
      File.chmod!(login, 0o755)
      use_folder(login)
      assert {{:error, :no_claude_login}, _log} = needs()
    end
  end
end
