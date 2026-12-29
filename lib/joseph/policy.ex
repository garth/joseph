defmodule Joseph.Policy do
  @moduledoc """
  The delegation policy: the YAML front matter of Joseph's
  AGENTS.md, which the server enforces, and the markdown body, which goes
  to Joseph as guidance.

  The file is `AGENTS.md` in the config location (`Joseph.Paths.get(:config)`).
  It is read each time it is needed, so an edit takes effect on the next
  task. Without a file, the starter template that ships with Joseph
  applies. A file that cannot be read as a policy is an error, and no task
  starts until it is fixed.

  Enforced so far:

    * `delegation.default_harness`
    * `delegation.default_model` and `delegation.default_effort`: what a
      task in the default harness is launched with when the request names
      neither. Left out, or `default`, the harness chooses.
    * `coordinator.harness`, `coordinator.model` and `coordinator.effort`:
      the same for Joseph's own session. The harness defaults to
      `delegation.default_harness`.
    * `delegation.reuse`: `new`, `per-workspace` or `per-topic`. Reuse by
      topic is not built (the topics of `Joseph.Topics` file messages and
      decide nothing here), so `per-topic` is enforced as `per-workspace`
      and the rest is left to Joseph.
    * `delegation.when_busy`: `queue`, `new-session` or `ask`
    * `delegation.max_concurrent`: how many tasks may be in a turn at
      once. `0` means no limit.
    * `workspaces.default`: `scratch` or `none`, the two types that need
      nothing else said
    * `workspaces.scratch_ttl`
    * `workspaces.repo_finish`: how a task in a `repo` workspace has to
      end. `pull-request` (the default) and `push` put the rule in the
      worker's instructions and make `complete_task` refuse while the
      worktree holds work that is not committed and pushed.
      `pull-request` also asks a task on a branch of its own for a pull
      request. `none` gives no rule and refuses nothing; work left in the
      worktree is still named in the report.
    * `workspaces.git_mode`: the git mode of a repository that names none
      in the server's configuration: `branch`, `direct` or `mixed` (the
      default). See `Joseph.Workspaces`.
    * `sandbox`: which tasks run in the sandbox (`sandboxed?/3`), by
      `default`, by workspace type under `workspaces` and by repository
      under `repos`, each `off` or `on`. `sandbox.folders` gives the
      tasks of a repository, or with `all` every sandboxed task, more
      folders (`sandbox_folders/2`), and `sandbox.no_push` names the
      repositories whose sandboxed tasks the server pushes nothing for
      (`push?/2`)
    * `limits`: the limits on messages between linked tasks
      (`Joseph.Messages`), each a whole number or, for a time, a duration
      such as `4h`. `0` turns one off. `peers_per_task` (4),
      `chain_hops` (12), `chain_messages_per_hour` (60),
      `identical_messages` (3), `chain_wall_time` (4h),
      `task_messages_per_day` (200), `task_wall_time` (8h),
      `peer_reply_wait` (30m) and `chain_join_window` (30m).
    * `links.across_repositories`: whether Joseph may link two tasks on
      different repositories. Off unless it is `true`.
    * `connectors`: the MCP servers whose tools change something outside
      this machine, such as a ticket system or a time tracker. Each entry
      has `server`, the server's name as it stands in its tools' names
      (`mcp__<server>__<tool>`), `label`, what the person calls it, and
      `read`, the tools that only read. A Claude Code task asks the
      person before it calls any other tool of that server, one the list
      has never heard of included (`connector/2`). `source`, where Claude
      Code has the server from, is needed only when it is not the usual one.

  A model or effort its harness does not take makes the file invalid, so a
  slip is found when the file is read and not when a task is launched.

  Other keys are accepted and ignored.
  """

  alias Joseph.Harness
  alias Joseph.Paths
  alias Joseph.Sessions.Session

  @reuse ~w(new per-workspace per-topic)
  @when_busy ~w(queue new-session ask)
  @repo_finish ~w(pull-request push none)
  @git_modes ~w(branch direct mixed)

  defstruct default_harness: "claude-code",
            default_model: nil,
            default_effort: nil,
            coordinator_harness: nil,
            coordinator_model: nil,
            coordinator_effort: nil,
            # The model and effort chosen in the web app for tasks in each
            # harness, by its name (`Joseph.Preferences.apply_to/1`).
            harness_defaults: %{},
            reuse: "per-workspace",
            when_busy: "queue",
            max_concurrent: 4,
            default_workspace: "scratch",
            scratch_ttl: 7 * 24 * 60 * 60,
            repo_finish: "pull-request",
            git_mode: "mixed",
            limits: %{},
            across_repositories: false,
            # Which tasks run in a sandbox (`sandboxed?/3`).
            sandbox: %{default: :off, workspaces: %{}, repos: %{}, folders: %{}, no_push: []},
            # What is wrong with that section, where a server with no
            # sandbox left it out (`load/0`).
            sandbox_problem: nil,

            # Each `%{server: name, label: text, read: [tool]}`.
            connectors: [],
            connectors_given?: false,
            body: "",
            version: nil

  @type t :: %__MODULE__{}

  # The limits on messages (`Joseph.Messages`): each one's name under
  # `limits:`, whether it is a count or a time, and its default.
  @limits [
    peers_per_task: {:count, 4},
    chain_hops: {:count, 12},
    chain_messages_per_hour: {:count, 60},
    identical_messages: {:count, 3},
    chain_wall_time: {:duration, 4 * 60 * 60},
    task_messages_per_day: {:count, 200},
    task_wall_time: {:duration, 8 * 60 * 60},
    peer_reply_wait: {:duration, 30 * 60},
    chain_join_window: {:duration, 30 * 60}
  ]

  @doc "The default limits on messages, by name, with times in seconds."
  def default_limits, do: Map.new(@limits, fn {name, {_kind, default}} -> {name, default} end)

  @doc "The limit `name` of `policy`, the default where the policy has none."
  def limit(%__MODULE__{limits: limits}, name), do: Map.get(limits, name, default_limits()[name])

  def path, do: Path.join(Paths.get(:config), "AGENTS.md")

  @doc """
  Reads the policy. Returns `{:ok, policy}` or `{:error, {:invalid_policy, problems}}`.

  On a server with no sandbox a mistake in the `sandbox` section stops
  nothing, since the section could sandbox nothing there. A key written
  twice is one, and so is a repository that is not listed. The section is
  then left out and `sandbox_problem` says what is wrong with it, which
  the log and the answer to `start_task` pass on. A section without a
  mistake counts there too: a task it puts in the sandbox is refused
  (`Joseph.Sandbox.able/4`).
  """
  def load do
    case File.read(path()) do
      {:ok, text} ->
        if Joseph.Sandbox.command(),
          do: read(text, &unset_empty/1),
          else: text |> read(&unset_empty/1, false) |> meant(text)

      {:error, :enoent} ->
        parse(File.read!(template()))

      {:error, reason} ->
        {:error, {:invalid_policy, ["#{path()}: #{:file.format_error(reason)}"]}}
    end
  end

  # Leaves out a `sandbox` section that is there twice, has a key twice or
  # names a repository that is not listed, as `read/3` does for one with
  # any other mistake.
  defp meant({:ok, %__MODULE__{sandbox_problem: nil} = policy}, text) do
    with {yaml, _body} <- split(text),
         {:ok, documents} = YamlElixir.read_all_from_string(yaml, maps_as_keywords: true),
         nil <- repeated(for {"sandbox", _} = pair <- List.last(documents) || [], do: pair),
         :ok <- listed(policy) do
      {:ok, policy}
    else
      :none -> {:ok, policy}
      {:error, {:invalid_policy, problems}} -> without_sandbox(policy, Enum.join(problems, "; "))
      key -> without_sandbox(policy, twice(key))
    end
  end

  defp meant(read, _text), do: read

  defp without_sandbox(policy, problem),
    do: {:ok, %{policy | sandbox: %__MODULE__{}.sandbox, sandbox_problem: problem}}

  defp twice(key), do: "the key #{inspect(key)} is there twice in one section"

  @doc """
  Reads the policy for a decision that protects something: whether a
  task runs in the sandbox, and whether the server pushes for one. The
  file itself has to be there, with front matter that opens, closes and
  sets something. `load/0` reads the starter in place of a missing file,
  and gives every setting its default for a file that is empty or was cut
  short. The defaults sandbox nothing and allow every push, so here each
  of those is `{:error, {:invalid_policy, problems}}`.

  So is anything this reader could understand in another way than it was
  meant: a key written twice, of which YAML keeps one, a second document,
  which would be read in place of the first, a name in the `sandbox`
  section that is no listed repository, and that section, or a key in it,
  with nothing under it, which `parse/1` reads as one that is not there.
  """
  def load_own do
    with {:ok, text} <- File.read(path()),
         {yaml, _body} <- split(text),
         {:ok, data} when data != %{} <- read_yaml(yaml),
         :ok <- one_reading(yaml),
         :ok <- known(data),
         {:ok, policy} <- read(text, & &1),
         :ok <- listed(policy) do
      {:ok, policy}
    else
      {:ok, _nothing} ->
        {:error, {:invalid_policy, ["#{path()}: the front matter sets nothing"]}}

      :none ->
        {:error, {:invalid_policy, ["#{path()}: no front matter that opens and closes"]}}

      {:error, {:invalid_policy, _problems}} = error ->
        error

      {:error, reason} ->
        {:error, {:invalid_policy, ["#{path()}: #{:file.format_error(reason)}"]}}
    end
  end

  @sections ~w(delegation workspaces coordinator limits links sandbox connectors)

  # A slip in the name of a section would leave the section out, and one
  # in `sandbox` would turn the sandbox off.
  defp known(data) do
    case Map.keys(data) -- @sections do
      [] ->
        :ok

      keys ->
        {:error,
         {:invalid_policy,
          for(key <- keys, do: "#{inspect(key)} is not a section the server knows")}}
    end
  end

  defp one_reading(yaml) do
    with {:ok, [document]} <- YamlElixir.read_all_from_string(yaml, maps_as_keywords: true),
         nil <- repeated(document) do
      :ok
    else
      {:ok, _documents} -> invalid("the front matter holds more than one document")
      {:error, error} -> invalid("front matter: " <> Exception.message(error))
      key -> invalid(twice(key))
    end
  end

  # The first key that is twice in one mapping, read as a list of pairs.
  defp repeated([{_key, _value} | _] = pairs) do
    keys = for {key, _value} <- pairs, do: key

    List.first(keys -- Enum.uniq(keys)) ||
      Enum.find_value(pairs, fn {_key, value} -> repeated(value) end)
  end

  defp repeated(list) when is_list(list), do: Enum.find_value(list, &repeated/1)
  defp repeated(_value), do: nil

  # A slip in a repository's name would leave the one that was meant out
  # of the sandbox, or let its work be pushed.
  defp listed(%__MODULE__{sandbox: sandbox}) do
    listed = Map.keys(Application.get_env(:joseph, :repos, %{}))

    named =
      for {key, names} <- [
            repos: Map.keys(sandbox.repos),
            folders: Map.keys(sandbox.folders) -- ["all"],
            no_push: sandbox.no_push
          ],
          name <- names,
          name not in listed,
          do: "sandbox.#{key} names #{inspect(name)}, which is not a listed repository"

    if named == [], do: :ok, else: {:error, {:invalid_policy, named}}
  end

  defp invalid(problem), do: {:error, {:invalid_policy, [problem]}}

  @doc "The starter AGENTS.md that ships with Joseph."
  def template, do: Application.app_dir(:joseph, "priv/templates/AGENTS.md")

  @doc """
  Reads a policy from the text of an AGENTS.md. A `sandbox` section with
  nothing under it, or a key in it with nothing, sets nothing, as in any
  other section.
  """
  def parse(text) when is_binary(text), do: read(text, &unset_empty/1)

  defp unset_empty(%{"sandbox" => section} = data),
    do: %{data | "sandbox" => filled(section || %{})}

  defp unset_empty(data), do: data

  defp filled(%{} = map),
    do: for({key, value} <- map, value != nil, into: %{}, do: {key, filled(value)})

  defp filled(value), do: value

  # `prepare` is given what the front matter says before it is checked.
  # With `strict?` false a mistake in the `sandbox` section is put in
  # `sandbox_problem`, and the section is left out.
  defp read(text, prepare, strict? \\ true) do
    # A text with no front matter is all guidance.
    {yaml, body} = with :none <- split(text), do: {"", text}

    with {:ok, data} <- read_yaml(yaml) do
      data = prepare.(data)
      delegation = section(data, "delegation")
      workspaces = section(data, "workspaces")
      coordinator = section(data, "coordinator")
      limits = section(data, "limits")
      links = section(data, "links")
      sandbox = section(data, "sandbox")
      defaults = %__MODULE__{}

      {sandbox, sandbox_problem} =
        case sandbox(data, sandbox) do
          {:error, problem} when not strict? -> {{:ok, defaults.sandbox}, problem}
          read -> {read, nil}
        end

      default_harness = string(delegation, "delegation.default_harness", defaults.default_harness)

      fields = [
        default_harness: default_harness,
        default_model: setting(delegation, "delegation.default_model"),
        default_effort: setting(delegation, "delegation.default_effort"),
        coordinator_harness: string(coordinator, "coordinator.harness", elem(default_harness, 1)),
        coordinator_model: setting(coordinator, "coordinator.model"),
        coordinator_effort: setting(coordinator, "coordinator.effort"),
        reuse: one_of(delegation, "delegation.reuse", @reuse, defaults.reuse),
        when_busy: one_of(delegation, "delegation.when_busy", @when_busy, defaults.when_busy),
        max_concurrent: count(delegation, "delegation.max_concurrent", defaults.max_concurrent),
        default_workspace:
          one_of(workspaces, "workspaces.default", ~w(scratch none), defaults.default_workspace),
        scratch_ttl: duration(workspaces, "workspaces.scratch_ttl", defaults.scratch_ttl),
        repo_finish:
          one_of(workspaces, "workspaces.repo_finish", @repo_finish, defaults.repo_finish),
        git_mode: one_of(workspaces, "workspaces.git_mode", @git_modes, defaults.git_mode),
        limits: limits(limits),
        across_repositories:
          one_of(links, "links.across_repositories", [true, false], defaults.across_repositories),
        sandbox: sandbox,
        sandbox_problem: {:ok, sandbox_problem},
        connectors: connectors(data["connectors"]),
        # `connectors: []` says that there are none. A file that leaves the
        # key out, or that lost its front matter, says nothing about them.
        connectors_given?: {:ok, is_list(data["connectors"])}
      ]

      case for {_field, {:error, problem}} <- fields, do: problem do
        [] ->
          values = for {field, {:ok, value}} <- fields, do: {field, value}
          policy = struct(%__MODULE__{body: String.trim(body), version: version(text)}, values)

          case unsupported(policy) do
            [] -> {:ok, policy}
            problems -> {:error, {:invalid_policy, problems}}
          end

        problems ->
          {:error, {:invalid_policy, problems}}
      end
    end
  end

  @doc """
  Decides what a request for a task does, given `occupant`: the session
  that already holds the workspace the task asks for, or `nil`.

  Returns `{action, rule}`, where `rule` names the setting that decided
  and `action` is one of:

    * `:new`: a new session, started as soon as the limits allow
    * `:behind`: a new session that waits until the occupant has finished
    * `:join`: the request goes into the occupant's queue
    * `:ask`: nothing happens, and Joseph is told to ask the user
  """
  def decide(%__MODULE__{}, nil), do: {:new, "workspace is free"}

  def decide(%__MODULE__{reuse: "new"}, %Session{}), do: {:behind, "delegation.reuse=new"}

  def decide(%__MODULE__{reuse: reuse, when_busy: when_busy}, %Session{status: status}) do
    cond do
      status not in ["queued", "starting", "running"] -> {:join, "delegation.reuse=#{reuse}"}
      when_busy == "queue" -> {:join, "delegation.when_busy=queue"}
      when_busy == "new-session" -> {:behind, "delegation.when_busy=new-session"}
      when_busy == "ask" -> {:ask, "delegation.when_busy=ask"}
    end
  end

  @doc "Whether another task may start a turn when `running` already are in one."
  def room?(%__MODULE__{max_concurrent: 0}, _running), do: true
  def room?(%__MODULE__{max_concurrent: max}, running), do: running < max

  @doc """
  How a task in a `repo` workspace has to end: `"pull-request"`, `"push"`
  or `"none"`. A policy that cannot be read counts as the default, so a
  slip in AGENTS.md does not switch the safeguard off.
  """
  def repo_finish do
    case load() do
      {:ok, %__MODULE__{repo_finish: repo_finish}} -> repo_finish
      _ -> %__MODULE__{}.repo_finish
    end
  end

  @doc """
  The git mode of a repository that names none: `"branch"`, `"direct"` or
  `"mixed"`. A policy that cannot be read counts as `"branch"`, the one
  mode that keeps every task off the default branch, so a slip in
  AGENTS.md does not open it.
  """
  def git_mode do
    case load() do
      {:ok, %__MODULE__{git_mode: git_mode}} -> git_mode
      _ -> "branch"
    end
  end

  @workspace_types ~w(repo scratch named none)

  @doc """
  How a task with a workspace of `type` (`"repo"`, `"scratch"`, `"named"`
  or `"none"`), in the repository `repo` if it has one, is to run, and
  the setting that says so: `{:off | :on, rule}`. `:on` is in the sandbox
  (`Joseph.Sandbox`) or not at all, and `:off` is as it does without one.

  The repository's own entry under `sandbox.repos` decides first, then
  the workspace type's under `sandbox.workspaces`, then `sandbox.default`,
  which is off unless the policy says otherwise.
  """
  def sandboxed?(%__MODULE__{sandbox: sandbox}, type, repo) do
    type = if type in @workspace_types, do: type, else: "none"

    cond do
      type == "repo" and is_binary(repo) and sandbox.repos[repo] != nil ->
        {sandbox.repos[repo], "sandbox.repos.#{repo}=#{sandbox.repos[repo]}"}

      sandbox.workspaces[type] != nil ->
        {sandbox.workspaces[type], "sandbox.workspaces.#{type}=#{sandbox.workspaces[type]}"}

      true ->
        {sandbox.default, "sandbox.default=#{sandbox.default}"}
    end
  end

  @doc """
  The folders the policy gives a sandboxed task in the repository `repo`
  (`nil` for a task in none) beyond its own: `{path, :read | :write}` for
  each entry under `sandbox.folders.all` and under the repository's name.
  An entry is a path, which the task may read, or a mapping with `path`
  and `write: true`.
  """
  def sandbox_folders(%__MODULE__{sandbox: %{folders: folders}}, repo) do
    Map.get(folders, "all", []) ++ if(is_binary(repo), do: Map.get(folders, repo, []), else: [])
  end

  @doc """
  Whether the server pushes the branch of a sandboxed task in `repo`:
  not for a repository under `sandbox.no_push`.
  """
  def push?(%__MODULE__{sandbox: %{no_push: no_push}}, repo), do: repo not in no_push

  # The `sandbox` section. A section that is there and is not a mapping is
  # a mistake, and so is a name or a value it does not know: a slip there
  # must not read as off. One with nothing in it gets here only from
  # `load_own/0`, for a server that has a sandbox.
  defp sandbox(data, section) do
    with :ok <- mapping(data, "sandbox"),
         :ok <- known(section, "sandbox", ~w(default workspaces repos folders no_push)),
         {:ok, default} <- mode(Map.get(section, "default", "off"), "sandbox.default"),
         {:ok, workspaces} <- switches(section, "sandbox.workspaces"),
         :ok <- known(workspaces, "sandbox.workspaces", @workspace_types),
         {:ok, repos} <- switches(section, "sandbox.repos"),
         {:ok, folders} <- folders(Map.get(section, "folders", %{})),
         {:ok, no_push} <- names(Map.get(section, "no_push", []), "sandbox.no_push") do
      {:ok,
       %{
         default: default,
         workspaces: workspaces,
         repos: repos,
         folders: folders,
         no_push: no_push
       }}
    end
  end

  defp folders(%{} = map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {name, entries}, {:ok, done} ->
      with true <- is_binary(name) and is_list(entries),
           folders = Enum.map(entries, &folder/1),
           false <- :error in folders do
        {:cont, {:ok, Map.put(done, name, folders)}}
      else
        _ ->
          {:halt,
           {:error,
            "sandbox.folders.#{name} must be a list of absolute paths, each a string or a " <>
              "mapping with path and write"}}
      end
    end)
  end

  defp folders(other), do: {:error, "sandbox.folders must be a mapping, not #{inspect(other)}"}

  defp folder("/" <> _ = path), do: if(".." in Path.split(path), do: :error, else: {path, :read})

  defp folder(%{"path" => path} = entry) when is_binary(path) do
    case {folder(path), Map.get(entry, "write", false), Map.keys(entry) -- ~w(path write)} do
      {{path, :read}, true, []} -> {path, :write}
      {{path, :read}, false, []} -> {path, :read}
      _ -> :error
    end
  end

  defp folder(_other), do: :error

  defp names(list, name) do
    if is_list(list) and Enum.all?(list, &is_binary/1),
      do: {:ok, list},
      else: {:error, "#{name} must be a list of names, not #{inspect(list)}"}
  end

  defp mapping(data, name) do
    case Map.get(data, name, %{}) do
      %{} -> :ok
      other -> {:error, "#{name} must be a mapping, not #{inspect(other)}"}
    end
  end

  defp known(map, name, allowed) do
    case Enum.reject(Map.keys(map), &(&1 in allowed)) do
      [] -> :ok
      unknown -> {:error, "#{name} does not take #{Enum.map_join(unknown, ", ", &inspect/1)}"}
    end
  end

  defp switches(section, name) do
    case Map.get(section, key(name), %{}) do
      %{} = map ->
        Enum.reduce_while(map, {:ok, %{}}, fn {entry, value}, {:ok, done} ->
          case mode(value, "#{name}.#{entry}") do
            {:ok, mode} when is_binary(entry) ->
              {:cont, {:ok, Map.put(done, entry, mode)}}

            {:ok, _} ->
              {:halt, {:error, "#{name} has a name that is not text: #{inspect(entry)}"}}

            error ->
              {:halt, error}
          end
        end)

      other ->
        {:error, "#{name} must be a mapping, not #{inspect(other)}"}
    end
  end

  # YAML reads a bare `on` or `off` as text and `true` or `false` as a
  # boolean, and people write both.
  defp mode(true, _name), do: {:ok, :on}
  defp mode(false, _name), do: {:ok, :off}
  defp mode("on", _name), do: {:ok, :on}
  defp mode("off", _name), do: {:ok, :off}
  defp mode(other, name), do: {:error, "#{name} must be on or off, not #{inspect(other)}"}

  @doc """
  What the policy says of the tool `name`, as a harness names it
  (`mcp__<server>__<tool>`), called on the MCP server `origin`:

    * `{:read, connector}` for a tool on a connector's `read` list
    * `{:change, connector}` for any other tool of a connector
    * `{:unsure, connector}` for a tool whose name begins like a
      connector's while `origin` is another server, or is not known
    * `nil` for a tool of no connector

  `origin` is what Claude Code says of the server, a map with its
  `"name"` and `"source"`. A tool's name alone does not tell which server
  has it: `a__b` in it may be the server `a__b` or the tool `b__…` of the
  server `a`, and a server of the same name can come from the task's own
  repository. A policy that cannot be read gives `nil`, and the caller then
  asks as it does for any tool.
  """
  def connector(name, origin) when is_binary(name) do
    with {:ok, %__MODULE__{connectors: connectors}} <- load(),
         %{} = connector <- Enum.find(connectors, &String.starts_with?(name, prefix(&1))) do
      tool = String.replace_prefix(name, prefix(connector), "")

      cond do
        not from?(connector, origin) -> {:unsure, connector}
        tool in connector.read -> {:read, connector}
        true -> {:change, connector}
      end
    else
      _ -> nil
    end
  end

  def connector(_name, _origin), do: nil

  defp prefix(%{server: server}), do: "mcp__#{server}__"

  defp from?(connector, %{"name" => name, "source" => source})
       when is_binary(name) and is_binary(source),
       do: plain(name) == plain(connector.server) and source in connector.sources

  defp from?(_connector, _origin), do: false

  # A server's name as a tool's name has it, with every other character
  # turned to `_`. Claude Code does not say how it treats a run of them, so
  # a run counts as one.
  defp plain(name) do
    name |> String.replace(~r/[^A-Za-z0-9-]+/, "_") |> String.trim("_")
  end

  defp connectors(nil), do: {:ok, []}

  defp connectors(entries) when is_list(entries) do
    entries = Enum.map(entries, &connector_entry/1)

    case Enum.filter(entries, &is_binary/1) do
      [] -> distinct(entries)
      problems -> {:error, Enum.join(problems, "; ")}
    end
  end

  defp connectors(other), do: {:error, "connectors must be a list, not #{inspect(other)}"}

  # Two entries that could both be meant by one tool, or that a person
  # could not tell apart on a request, are an error.
  defp distinct(entries) do
    pairs = for {a, i} <- Enum.with_index(entries), b <- Enum.drop(entries, i + 1), do: {a, b}

    problem =
      Enum.find_value(pairs, fn {a, b} ->
        cond do
          plain(a.server) == plain(b.server) ->
            "connectors: #{a.server} and #{b.server} are the same server"

          String.starts_with?(prefix(a), prefix(b)) or String.starts_with?(prefix(b), prefix(a)) ->
            "connectors: a tool's name cannot tell #{a.server} from #{b.server}"

          same_label?(a.label, b.label) ->
            "connectors: #{a.server} and #{b.server} have the same label"

          true ->
            nil
        end
      end)

    if problem, do: {:error, problem}, else: {:ok, entries}
  end

  defp same_label?(a, b),
    do: String.downcase(String.trim(a)) == String.downcase(String.trim(b))

  # Where Claude Code has a server from. A connector of the person's
  # claude.ai account is `claudeai`. Any other is one that they set up
  # themselves, and not one that a repository (`project`) or a plugin brings.
  defp sources("claude_ai_" <> _), do: ["claudeai"]
  defp sources(_server), do: ~w(user local managed enterprise)

  # The name is checked against what a harness makes of a server's name,
  # so that an entry that could never match is found when the file is read.
  defp connector_entry(%{"server" => server} = entry) when is_binary(server) do
    label = Map.get(entry, "label", server)
    read = Map.get(entry, "read") || []
    source = Map.get(entry, "source")

    cond do
      not String.match?(server, ~r/\A[A-Za-z0-9_-]+\z/) ->
        "connectors: server must be the name in its tools' names, " <>
          "letters, digits, _ and - only, not #{inspect(server)}"

      not (is_binary(label) and String.trim(label) != "") ->
        "connectors: the label of #{server} must be a string, not #{inspect(label)}"

      not (is_list(read) and Enum.all?(read, &is_binary/1)) ->
        "connectors: read of #{server} must be a list of tool names, not #{inspect(read)}"

      not (is_nil(source) or (is_binary(source) and source != "")) ->
        "connectors: source of #{server} must be a string, not #{inspect(source)}"

      true ->
        sources = if source, do: [source], else: sources(server)
        %{server: server, label: label, read: read, sources: sources}
    end
  end

  defp connector_entry(other),
    do: "connectors: each entry needs a server, not #{inspect(other)}"

  defp split(text) do
    case Regex.run(~r/\A---[ \t]*\r?\n(.*?)\r?\n---[ \t]*(?:\r?\n(.*))?\z/s, text) do
      [_, yaml] -> {yaml, ""}
      [_, yaml, body] -> {yaml, body}
      nil -> :none
    end
  end

  defp read_yaml(yaml) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, %{} = data} ->
        {:ok, data}

      {:ok, nil} ->
        {:ok, %{}}

      {:ok, _other} ->
        {:error, {:invalid_policy, ["the front matter must be a mapping"]}}

      {:error, error} ->
        {:error, {:invalid_policy, ["front matter: " <> Exception.message(error)]}}
    end
  end

  defp section(data, key) do
    case data[key] do
      %{} = section -> section
      _ -> %{}
    end
  end

  defp key(name), do: name |> String.split(".") |> List.last()

  defp string(section, name, default) do
    case Map.get(section, key(name), default) do
      value when is_binary(value) and value != "" -> {:ok, value}
      other -> {:error, "#{name} must be a string, not #{inspect(other)}"}
    end
  end

  # A model or effort: a string, or nothing for the harness's own choice.
  defp setting(section, name) do
    case Map.get(section, key(name)) do
      nil -> {:ok, nil}
      value when is_binary(value) -> {:ok, Harness.setting(value)}
      other -> {:error, "#{name} must be a string, not #{inspect(other)}"}
    end
  end

  # The models and efforts the policy names that their harness does not
  # take. A harness that is not configured is reported when it is asked
  # for, as it was before these settings existed.
  defp unsupported(%__MODULE__{} = policy) do
    for {where, harness, model, effort} <- [
          {"delegation.default_model and default_effort", policy.default_harness,
           policy.default_model, policy.default_effort},
          {"coordinator.model and effort", policy.coordinator_harness, policy.coordinator_model,
           policy.coordinator_effort}
        ],
        {:error, {:unsupported, _, _, _, _} = refusal} <- [Harness.check(harness, model, effort)],
        do: "#{where}: #{Harness.refusal(refusal)}"
  end

  defp one_of(section, name, allowed, default) do
    value = Map.get(section, key(name), default)

    if value in allowed,
      do: {:ok, value},
      else: {:error, "#{name} must be one of #{Enum.join(allowed, ", ")}, not #{inspect(value)}"}
  end

  defp limits(section) do
    fields =
      for {name, {kind, default}} <- @limits do
        key = "limits.#{name}"

        {name,
         if(kind == :count,
           do: count(section, key, default),
           else: duration(section, key, default)
         )}
      end

    case for {_name, {:error, problem}} <- fields, do: problem do
      [] -> {:ok, Map.new(fields, fn {name, {:ok, value}} -> {name, value} end)}
      problems -> {:error, Enum.join(problems, "; ")}
    end
  end

  defp count(section, name, default) do
    case Map.get(section, key(name), default) do
      value when is_integer(value) and value >= 0 -> {:ok, value}
      other -> {:error, "#{name} must be a whole number of 0 or more, not #{inspect(other)}"}
    end
  end

  @units %{"s" => 1, "m" => 60, "h" => 3600, "d" => 86_400}

  defp duration(section, name, default) do
    value = Map.get(section, key(name), default)

    with false <- is_integer(value) and value >= 0,
         true <- is_binary(value),
         [_, number, unit] <- Regex.run(~r/\A(\d+)([smhd])\z/, value) do
      {:ok, String.to_integer(number) * @units[unit]}
    else
      true -> {:ok, value}
      _ -> {:error, "#{name} must be a time such as 7d, 12h or 30m, not #{inspect(value)}"}
    end
  end

  defp version(text) do
    :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower) |> String.slice(0, 12)
  end
end
