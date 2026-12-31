defmodule Joseph.Harness.ClaudeCode.Login do
  @moduledoc """
  The checks on the folder the server keeps Claude Code's sign-in in
  (`Joseph.Harness.ClaudeCode.login_dir/0`), and the one way the server
  reads the file in it.

  Every sandboxed Claude Code task is given that folder to write to, so
  it has to be a folder of the sign-in's own, apart from everything a
  task may not reach, and closed to other users. `folder/1` takes it
  only when it is

    * given as an absolute path with no `.` or `..` in it;
    * a folder itself, and not a link to one;
    * reached only through folders in which nobody but the server's user
      and root can put another in its place: each belongs to one of the
      two, and is closed to writing by others or has the sticky bit, as
      `/tmp` has. `Joseph.Sandbox.plan/3` also refuses one that is
      reached through a folder a task can write to, so the path still
      leads to the folder that was checked when it is mounted;
    * the server's user's own, with no access for its group or for
      others (mode 0700);
    * not the user's home, and not a folder that holds it;
    * not Claude Code's own folder (`~/.claude`, and `CLAUDE_CONFIG_DIR`
      when the server has one) or Codex's (`~/.codex`, and `CODEX_HOME`),
      nor inside one, nor a folder that holds one: the conversations and
      settings there are not for a task;
    * apart from the folder of the other agent's sign-in in the same way;
    * apart from the server's own folders (the runtime folder, the
      files, the attachments, the configuration, the vault, the
      sandboxes, the workspaces and the scratch folders): neither inside
      one nor holding one;
    * not the database's folder, nor a folder that holds it. It may be
      inside that folder, because on many machines the database is in
      the folder that holds everything else.

  Folders are compared by where they really are, with every link on the
  way followed (`Joseph.Workspaces.Git.Dirs.real/1`).

  The tasks write `.credentials.json` there, so the server takes nothing
  about it from its path. `read/1` opens it once through
  `Joseph.VerifiedFile`, which gives only a plain file with one name at
  that very place and never follows a link or waits on a FIFO, and then
  checks and reads the open file: it has to belong to the server's user,
  be closed to writing by its group and by others, and hold no more than
  a mebibyte. Claude Code renews the sign-in by writing a new file and
  renaming it over the old one, and such a file passes.

  `check/1` is what a sandboxed start asks: the folder, and a sign-in in
  the file (`sign_in/1`). What is wrong goes to the log in the server's
  own words, and never anything the file holds.

  Codex's sign-in for sandboxed tasks is kept the same way, in a folder of
  its own with `auth.json` in it (`Joseph.Harness.Codex.login_dir/0`), and
  `check_codex/1` asks the same of it, with the shapes Codex takes for a
  sign-in: one with ChatGPT, an API key, or another of those it knows.
  """

  import Bitwise

  require Logger

  alias Joseph.{Paths, StrictJson, VerifiedFile}
  alias Joseph.Workspaces.Git.Dirs

  @name ".credentials.json"
  @codex_name "auth.json"
  @max_bytes 1_048_576

  # A test puts something in the file's place just before it is opened,
  # with a function under this key in the reading process's dictionary
  # (`Joseph.VerifiedFile`'s `:before_open`).
  @before_open {__MODULE__, :before_open}

  # The server's own folders, which the sign-in's folder must be apart
  # from, with the words the log has for each.
  @roots [
    runtime: "runtime folder",
    files: "folder of the tasks' files",
    uploads: "folder of attachments",
    config: "configuration folder",
    vault: "vault",
    sandboxes: "folder of the sandboxes",
    workspaces: "folder of the workspaces",
    scratch: "scratch folder"
  ]

  @doc "Where the sign-in's file is in the folder `dir`."
  def file(dir), do: Path.join(dir, @name)

  @doc """
  The sign-in's folder for a sandboxed task, when `dir` may be given to
  one and holds a sign-in: `{:ok, path}`, the folder to mount and to name
  to Claude Code. Anything else is `{:error, :no_claude_login}`, with the
  cause in the log.
  """
  def check(dir) do
    with {:ok, path} <- folder(dir),
         :ok <- sign_in(path) do
      {:ok, path}
    else
      {:error, reason} ->
        Logger.error(
          "Sandbox: the folder of Claude Code's sign-in (JOSEPH_CLAUDE_LOGIN_DIR) was not " <>
            "given to a task: " <> explain(reason)
        )

        {:error, :no_claude_login}
    end
  end

  @doc """
  As `check/1`, for the folder of Codex's sign-in: `{:ok, path}`, or
  `{:error, :no_codex_login}` with the cause in the log.
  """
  def check_codex(dir) do
    with {:ok, path} <- folder(dir, Joseph.Harness.ClaudeCode.login_dir()),
         {:ok, %{text: text}} <- read(path, @codex_name),
         :ok <- codex_sign_in(text) do
      {:ok, path}
    else
      {:error, reason} ->
        Logger.error(
          "Sandbox: the folder of Codex's sign-in (JOSEPH_CODEX_LOGIN_DIR) was not " <>
            "given to a task: " <> String.replace(explain(reason), @name, @codex_name)
        )

        {:error, :no_codex_login}
    end
  end

  # What each kind of sign-in is kept under in Codex's auth.json, by the
  # name `auth_mode` has for it. This is what Codex 0.177.0 reads
  # (`AuthDotJson` in its `login` crate): it refuses a file with another
  # mode, with any of these in the wrong shape, or with a name twice.
  @codex_modes %{
    "apikey" => "OPENAI_API_KEY",
    "chatgpt" => "tokens",
    "chatgptAuthTokens" => "tokens",
    "personalAccessToken" => "personal_access_token",
    "agentIdentity" => "agent_identity",
    "bedrockApiKey" => "bedrock_api_key",
    "bedrockAccessKeys" => "bedrock_access_keys"
  }

  # Whether the text of an auth.json is a sign-in Codex can start with.
  # Without `auth_mode`, as in files of older versions, one kind has to be
  # there. An object with nothing in it passes Codex's own check of the
  # file, but no request could be made with it.
  defp codex_sign_in(text) do
    with {:ok, %{} = auth} <- StrictJson.decode(text),
         kinds = @codex_modes |> Map.values() |> Enum.uniq(),
         held = Enum.filter(kinds, &(not empty?(&1, auth[&1]))),
         true <- Enum.all?(held, &codex_kind?(&1, auth[&1])) do
      case auth["auth_mode"] do
        nil when held != [] -> :ok
        mode when is_map_key(@codex_modes, mode) -> held_or_none(@codex_modes[mode] in held)
        _ -> {:error, :no_codex_sign_in}
      end
    else
      false -> {:error, :no_codex_sign_in}
      {:error, :repeated_name} -> {:error, :repeated_name}
      _not_an_object -> {:error, :not_json}
    end
  end

  # A kind that is not there. Only one that is text may be empty text.
  @codex_text ~w(OPENAI_API_KEY personal_access_token agent_identity)

  defp empty?(kind, value), do: value == nil or (value == "" and kind in @codex_text)

  defp held_or_none(true), do: :ok
  defp held_or_none(false), do: {:error, :no_codex_sign_in}

  # Whether a kind has what Codex requires of it, and what is optional in
  # the shape Codex takes. A field with nothing in it passes Codex's own
  # reading of the file, but no request could be made with it. Codex reads who
  # is signed in from the ID token as it loads the file.
  defp codex_kind?("tokens", %{"id_token" => id} = tokens) do
    jwt?(id) and filled?(tokens["access_token"]) and is_binary(tokens["refresh_token"]) and
      optional?(tokens, ~w(account_id login_owner_id))
  end

  defp codex_kind?("bedrock_api_key", %{} = key),
    do: filled?(key["api_key"]) and filled?(key["region"])

  defp codex_kind?("bedrock_access_keys", %{} = keys) do
    filled?(keys["access_key_id"]) and filled?(keys["secret_access_key"]) and
      optional?(keys, ~w(session_token))
  end

  defp codex_kind?("agent_identity", %{} = record) do
    Enum.all?(~w(agent_runtime_id agent_private_key), &filled?(record[&1])) and
      Enum.all?(~w(account_id chatgpt_user_id plan_type), &is_binary(record[&1])) and
      is_boolean(record["chatgpt_account_is_fedramp"]) and optional?(record, ~w(email task_id))
  end

  defp codex_kind?(kind, value), do: kind in @codex_text and filled?(value)

  defp optional?(fields, names),
    do: Enum.all?(names, &(fields[&1] == nil or is_binary(fields[&1])))

  defp jwt?(token) do
    with true <- is_binary(token),
         [head, claims, signature] when head != "" and signature != "" <-
           String.split(token, "."),
         {:ok, json} <- Base.url_decode64(claims, padding: false),
         {:ok, %{}} <- Jason.decode(json) do
      true
    else
      _ -> false
    end
  end

  defp filled?(value), do: is_binary(value) and value != ""

  @doc """
  Whether `dir` may be the sign-in's folder of sandboxed tasks (see the
  moduledoc): `{:ok, path}` with the folder's real path, which is the one
  that was checked and the one to use from here on, or `{:error, reason}`
  for `explain/1`. `other` is the folder of the other agent's sign-in,
  when there is one.
  """
  def folder(dir, other \\ Joseph.Harness.Codex.login_dir())

  def folder(dir, other) when is_binary(dir) do
    with :ok <- plain_path(dir),
         path = Path.expand(dir),
         :ok <- private(path),
         :ok <- steady(path),
         real = Dirs.real(path),
         :ok <- apart(real, other) do
      {:ok, real}
    end
  end

  def folder(_dir, _other), do: {:error, :not_absolute}

  defp plain_path(dir) do
    if Path.type(dir) == :absolute and Enum.all?(Path.split(dir), &(&1 not in [".", ".."])),
      do: :ok,
      else: {:error, :not_absolute}
  end

  # The folder itself, by its own name: a link in its place is not
  # followed.
  defp private(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory, uid: owner, mode: mode}} ->
        cond do
          owner != uid() -> {:error, :not_owned}
          (mode &&& 0o077) != 0 -> {:error, :open_to_others}
          true -> :ok
        end

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, :link}

      {:ok, %File.Stat{}} ->
        {:error, :not_a_folder}

      {:error, _reason} ->
        {:error, :no_folder}
    end
  end

  # Whoever can write to a folder on the way can rename what is in it,
  # and with the sticky bit only what is their own.
  defp steady(path) do
    owners = [0, uid()]

    steady? =
      Enum.all?(Dirs.passed(path), fn place ->
        with {:ok, %File.Stat{uid: holder, mode: mode}} <- File.lstat(Path.dirname(place)),
             {:ok, %File.Stat{uid: owner}} <- File.lstat(place) do
          holder in owners and owner in owners and
            ((mode &&& 0o022) == 0 or (mode &&& 0o1000) != 0)
        else
          _ -> false
        end
      end)

    if steady?, do: :ok, else: {:error, :replaceable}
  end

  defp apart(real, other) do
    home = Dirs.real(Joseph.Sandbox.user_home())

    cond do
      within?(home, real) ->
        {:error, :home}

      Enum.any?(claude_folders(home), &touches?(real, &1)) ->
        {:error, :claude_folder}

      Enum.any?(codex_folders(home), &touches?(real, &1)) ->
        {:error, :codex_folder}

      is_binary(other) and touches?(real, Dirs.real(other)) ->
        {:error, :other_sign_in}

      root = Enum.find(roots(), fn {_key, path} -> touches?(real, path) end) ->
        {:error, {:server_folder, elem(root, 0)}}

      within?(database_dir(), real) ->
        {:error, {:server_folder, :database}}

      true ->
        :ok
    end
  end

  # Where Claude Code keeps everything else of the user's.
  defp claude_folders(home) do
    configured = [
      System.get_env("CLAUDE_CONFIG_DIR"),
      Application.get_env(:joseph, :claude_config_dir)
    ]

    [
      Path.join(home, ".claude")
      | for(dir <- configured, is_binary(dir) and dir != "", do: Dirs.real(dir))
    ]
  end

  defp codex_folders(home),
    do: [Path.join(home, ".codex"), Dirs.real(Joseph.Harness.Codex.Transcript.home())]

  # Whether one of the two folders is the other, or is in it.
  defp touches?(one, two), do: within?(one, two) or within?(two, one)

  defp roots, do: for({key, _words} <- @roots, do: {key, Dirs.real(Paths.get(key))})

  defp database_dir do
    case Application.get_env(:joseph, Joseph.Repo, [])[:database] do
      path when is_binary(path) -> path |> Path.dirname() |> Dirs.real()
      _ -> nil
    end
  end

  defp within?(nil, _folder), do: false

  defp within?(path, folder),
    do: path == folder or String.starts_with?(path, String.trim_trailing(folder, "/") <> "/")

  @doc """
  Whether the file in the folder `dir` holds a sign-in Claude Code can
  use: `:ok`, or `{:error, reason}` for `explain/1`. It is one when the
  file is JSON with an access token under `claudeAiOauth`, and no name twice
  in one object, since Claude Code might then read another token than the
  one looked at (`Joseph.StrictJson`).
  """
  def sign_in(dir) do
    with {:ok, %{text: text}} <- read(dir) do
      case StrictJson.decode(text) do
        {:ok, %{"claudeAiOauth" => %{"accessToken" => token}}}
        when is_binary(token) and token != "" ->
          :ok

        {:ok, _other} ->
          {:error, :no_sign_in}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Reads the sign-in's file in the folder `dir`, or the file `name` there:
  `{:ok, %{text: text, mtime: seconds}}`, with the time the file was last
  written, or `{:error, reason}`: `:no_file`, `:refused` (not a plain file
  with one name at that place, or one that could not be opened in time),
  `:file_not_owned`, `:file_open_to_writing`, `:too_large`, or what the
  read gave.

  The file is opened once, and what is checked and read is the open
  file.
  """
  def read(dir, name \\ @name) do
    # This look only tells a file that is not there from one that is
    # refused. Nothing else is taken from it.
    case File.lstat(Path.join(dir, name)) do
      {:error, :enoent} -> {:error, :no_file}
      _ -> read_open(dir, name)
    end
  end

  defp read_open(dir, name) do
    case VerifiedFile.open(dir, [name], before_open: Process.get(@before_open)) do
      {:ok, file} ->
        try do
          with {:ok, stat} <- stat(file),
               :ok <- own(stat),
               {:ok, text} <- VerifiedFile.read(file, @max_bytes) do
            {:ok, %{text: text, mtime: stat.mtime}}
          end
        after
          VerifiedFile.close(file)
        end

      :error ->
        {:error, :refused}
    end
  end

  defp stat(%{fd: fd}) do
    with {:ok, info} <- :file.read_file_info(fd, time: :posix),
         do: {:ok, File.Stat.from_record(info)}
  end

  # Claude Code writes the file for its user alone. Reading is not
  # looked at: only who may change what the server and the tasks sign in
  # with.
  defp own(%File.Stat{uid: owner, mode: mode, size: size}) do
    cond do
      owner != uid() -> {:error, :file_not_owned}
      (mode &&& 0o022) != 0 -> {:error, :file_open_to_writing}
      size > @max_bytes -> {:error, :too_large}
      true -> :ok
    end
  end

  # The user the server runs as, or `nil` when that cannot be read, which
  # no file belongs to.
  defp uid do
    case File.stat("/proc/self") do
      {:ok, %File.Stat{uid: uid}} -> uid
      {:error, _reason} -> nil
    end
  end

  @doc "What is wrong with the folder or its file, in words for the log."
  def explain(:not_absolute), do: "it is not an absolute path with no . or .. in it"
  def explain(:no_folder), do: "the folder is not there"
  def explain(:link), do: "it is a symbolic link, and has to be the folder itself"
  def explain(:not_a_folder), do: "it is not a folder"
  def explain(:not_owned), do: "it does not belong to the user the server runs as"

  def explain(:open_to_others),
    do: "its group or other users have access to it, and it has to be closed to them (mode 0700)"

  def explain(:replaceable),
    do:
      "a folder on the way to it belongs to another user, or can be written by its group or " <>
        "by others, so somebody else could put another folder in its place"

  def explain(:home), do: "it is the user's home folder, or holds it"

  def explain(:claude_folder),
    do:
      "it is Claude Code's own folder, or is inside it or holds it, and the sign-in has to " <>
        "be in a folder of its own"

  def explain(:codex_folder),
    do:
      "it is Codex's own folder, or is inside it or holds it, and the sign-in has to be in " <>
        "a folder of its own"

  def explain(:other_sign_in),
    do: "it is the folder of the other agent's sign-in, or is inside it or holds it"

  def explain({:server_folder, :database}), do: "it is the database's folder, or holds it"

  def explain({:server_folder, key}),
    do: "it is inside the server's #{Keyword.fetch!(@roots, key)}, or holds it"

  def explain(:no_file), do: "#{@name} is not in it"

  def explain(:repeated_name),
    do: "#{@name} in it has the same name twice in one object, so it is not clear what it says"

  def explain(:refused),
    do:
      "#{@name} in it is not a plain file with one name, or could not be opened in time: " <>
        "a link is not followed"

  def explain(:file_not_owned),
    do: "#{@name} in it does not belong to the user the server runs as"

  def explain(:file_open_to_writing),
    do: "#{@name} in it can be written by its group or by other users"

  def explain(:too_large), do: "#{@name} in it holds more than #{@max_bytes} bytes"
  def explain(:not_json), do: "#{@name} in it is not JSON"

  def explain(:no_codex_sign_in),
    do:
      "#{@name} in it is not a sign-in Codex can use: run codex login with CODEX_HOME set to " <>
        "this folder"

  def explain(:no_sign_in),
    do:
      "#{@name} in it holds no sign-in: run /login in a Claude Code that keeps its sign-in " <>
        "in this folder"

  def explain(reason), do: "#{@name} in it could not be read: #{Joseph.Failure.name(reason)}"
end
