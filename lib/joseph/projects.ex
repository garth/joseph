defmodule Joseph.Projects do
  @moduledoc """
  Projects: the place a task works in, which the web app names on a
  task's card and page. The web app colours tasks and messages by topic
  (`Joseph.Topics`), not by project.

  A project is not stored anywhere. It is the name of the place a task
  works in: the repository of a `repo` workspace, or the name of a `named`
  workspace. A task in a scratch area, or with no workspace, has none.

  A message from Joseph carries the names of the projects it is
  about in its `user_notified` event, under `projects`. `about/1` turns
  what Joseph gave `notify_user` into names, and `inferred/1`
  works them out from the turn when it gave nothing.

  The same event holds the IDs of the tasks the message is about, under
  `tasks`, which is what the dashboard filters the conversation by.
  `tags/2` gives both, from `about` or from the turn in the same way.
  """

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Sessions.{Event, Session}
  alias Joseph.Workspaces.Workspace

  @doc "The project a workspace or a session belongs to, or `nil`."
  def of(%Workspace{type: "repo", repo: repo}) when is_binary(repo), do: repo
  def of(%Workspace{type: "named", vault_path: "workspaces/" <> name}), do: name
  def of(%Session{workspace_id: nil}), do: nil
  def of(%Session{workspace_id: id}), do: of(Repo.get(Workspace, id))
  def of(_other), do: nil

  @doc """
  The projects named by `about`, the argument of that name to
  `notify_user`: a list in which each entry is a task's ID, a task's name
  or a project's name. An entry that is none of these is left out, and so
  is a task that has no project. A name is taken as a project's only when
  it is a listed repository or a named workspace that exists, so that a
  word Joseph made up is not taken for one.
  """
  def about(about) when is_binary(about), do: about([about])

  def about(about) when is_list(about) do
    about
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&named(String.trim(&1)))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  def about(_about), do: []

  @doc """
  What a message from Joseph is about, as stored in its `user_notified`
  event: `%{projects: names, tasks: ids}`. With `about` it is what that
  names; without it (`nil`), it is worked out from the turn of `caller`,
  as `inferred/1` does for the projects.
  """
  def tags(%Session{} = caller, nil) do
    sessions = turn_sessions(caller)
    %{projects: projects_of(sessions), tasks: task_ids(sessions)}
  end

  def tags(_caller, about), do: %{projects: about(about), tasks: tasks(about)}

  @doc """
  The IDs of the tasks named by `about`: each entry that is a task's ID
  or a task's name. A project's name names no task.
  """
  def tasks(about) when is_binary(about), do: tasks([about])

  def tasks(about) when is_list(about) do
    about
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&(task_by_id(&1) || task_named(&1)))
    |> task_ids()
  end

  def tasks(_about), do: []

  @doc """
  The projects Joseph's current turn is about, for a message it
  sent without saying: the project of the task whose report the turn
  answers, and those of the tasks it has started since the turn began. A
  turn that answers the user and starts nothing is about none.
  """
  def inferred(%Session{} = session), do: session |> turn_sessions() |> projects_of()

  # The task whose report the current turn answers, and the tasks started
  # since the turn began. A turn that answers the user starts with none.
  defp turn_sessions(%Session{id: id}) do
    began =
      Repo.all(
        from e in Event,
          where: e.session_id == ^id and e.type in ["input_delivered", "input_sent"],
          order_by: [desc: e.seq],
          limit: 50,
          select: {e.sender, e.payload, e.inserted_at}
      )
      |> Enum.find(fn {_sender, payload, _at} -> payload["reason"] == nil end)

    case began do
      nil ->
        []

      {sender, _payload, at} ->
        started =
          Repo.all(
            from s in Session,
              where: s.parent_id == ^id and s.created_at >= ^at,
              order_by: s.created_at
          )

        Enum.reject([reporter(sender) | started], &is_nil/1)
    end
  end

  defp projects_of(sessions) do
    sessions
    |> Enum.map(&of/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # Joseph's own session is never a task a message is about.
  defp task_ids(sessions) do
    sessions
    |> Enum.reject(&(is_nil(&1) or &1.kind == "coordinator"))
    |> Enum.map(& &1.id)
    |> Enum.uniq()
  end

  defp reporter("session/" <> id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(Session, id)
      :error -> nil
    end
  end

  defp reporter(_sender), do: nil

  defp named(""), do: nil

  defp named(entry) do
    task = task_by_id(entry)

    cond do
      task -> of(task)
      entry in listed_repos() -> entry
      named_workspace?(entry) -> entry
      true -> of(task_named(entry))
    end
  end

  defp task_by_id(entry) do
    case Ecto.UUID.cast(entry) do
      {:ok, id} -> Repo.get(Session, id)
      :error -> nil
    end
  end

  defp named_workspace?(name) do
    Repo.exists?(
      from w in Workspace, where: w.type == "named" and w.vault_path == ^("workspaces/" <> name)
    )
  end

  # Names are not unique, so the newest task of that name is meant.
  defp task_named(name) do
    Repo.one(
      from s in Session,
        where: s.name == ^name and s.kind != "coordinator",
        order_by: [desc: s.created_at],
        limit: 1
    )
  end

  defp listed_repos do
    for {name, _path} <- Application.get_env(:joseph, :repos, %{}), do: to_string(name)
  end
end
