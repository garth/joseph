defmodule Joseph.MCP.WorkspaceIconTools do
  @moduledoc """
  Joseph's tools for the icons of projects (`Joseph.Workspaces.Icons`):
  `set_workspace_icon` and `clear_workspace_icon`. `Joseph.MCP.Tools`
  lists them with the others and passes their calls here.

  An icon belongs to a listed repository or a named workspace, which the
  tools call the workspace. The picture comes from a task's files area,
  from a file the user attached, or from the project's own favicon, found
  again. Every picture is checked as any icon is
  (`Joseph.Workspaces.IconImage`), and one that fails changes nothing.
  """

  alias Joseph.Sessions.Session
  alias Joseph.Workspaces.{Icon, IconImage, Icons}

  @workspace %{
    type: "string",
    description:
      "The listed repository (as list_repos names it) or the named workspace (its " <>
        "name, such as notes or clients/acme) the icon belongs to. Every task in the " <>
        "repository, in any worktree, shows it."
  }

  @kind %{
    type: "string",
    enum: Icons.kinds(),
    description:
      "repo or named, needed only when a repository and a named workspace have the " <>
        "same name."
  }

  @definitions [
    %{
      name: "set_workspace_icon",
      roles: [:coordinator],
      description:
        "Give a repository or a named workspace an icon, which the web app shows on " <>
          "every task there and in the workspaces list in place of the generic one. " <>
          "Give exactly one of image, attachment and detect. " <>
          "image is a picture a task made or found, in its files area; attachment is a " <>
          "picture the user attached; detect: true looks for the project's own favicon " <>
          "again (the server does that by itself when a workspace is added, so use it " <>
          "only when the user asks, or after an icon was cleared). " <>
          "The picture must be SVG, PNG, ICO, JPEG, WebP or GIF, at most " <>
          "#{div(IconImage.max_bytes(), 1024)} KB and #{IconImage.max_side()} pixels a " <>
          "side; it is best square. An SVG with script, links to other files or " <>
          "anything else that could act is refused: have a task make a PNG of it " <>
          "instead. The icon chosen stays until it is changed or cleared.",
      inputSchema: %{
        type: "object",
        properties: %{
          workspace: @workspace,
          kind: @kind,
          image: %{
            type: "string",
            description:
              "The address of the picture in a task's files area, such as " <>
                "/files/<task id>/icon.png."
          },
          attachment: %{
            type: "string",
            description:
              "The id of a picture the user attached, as the joseph-attachments block " <>
                "gives it."
          },
          detect: %{
            type: "boolean",
            description: "true to look for the project's own favicon again."
          }
        },
        required: ["workspace"]
      }
    },
    %{
      name: "clear_workspace_icon",
      roles: [:coordinator],
      description:
        "Take the icon of a repository or a named workspace away, so that the generic " <>
          "icon is shown. The server does not put a favicon back by itself afterwards; " <>
          "set_workspace_icon with detect: true does.",
      inputSchema: %{
        type: "object",
        properties: %{workspace: @workspace, kind: @kind},
        required: ["workspace"]
      }
    }
  ]

  @doc "The tools' definitions, for `Joseph.MCP.Tools`."
  def definitions, do: @definitions

  @doc "The tools' names."
  def names, do: Enum.map(@definitions, & &1.name)

  @doc """
  Runs the tool `name` for `caller`. Returns `{:ok, result}` or
  `{:error, message}`, the message being text for Joseph.
  """
  def run(%Session{} = caller, "set_workspace_icon", args) do
    with {:ok, {kind, name, root}} <- project(args) do
      case source(args) do
        {:ok, :detect} ->
          case Icons.detect(kind, name, root, force: true) do
            {:ok, %Icon{} = icon} ->
              {:ok, answer(icon)}

            {:error, :not_found} ->
              {:error,
               "no favicon was found in #{name}, so its icon is as it was. Ask the user " <>
                 "for a picture, or have a task make one."}

            {:ok, :kept} ->
              {:error,
               "the icon of #{name} was changed while its favicon was looked for, so the " <>
                 "newer change stands and the favicon was not put over it."}

            {:error, :failed} ->
              {:error,
               "looking for the favicon in #{name} failed, so its icon is as it was. Ask " <>
                 "the user for a picture, or have a task make one."}
          end

        {:ok, image, attachment} ->
          with {:ok, bytes, origin} <- read(caller, image, attachment),
               {:ok, icon} <- set(kind, name, bytes, origin),
               do: {:ok, answer(icon)}

        {:error, _} = error ->
          error
      end
    end
  end

  def run(%Session{}, "clear_workspace_icon", args) do
    with {:ok, {kind, name, _root}} <- project(args) do
      {:ok, _row} = Icons.clear(kind, name)
      {:ok, %{workspace: name, kind: kind, icon: nil}}
    end
  end

  defp project(args) do
    case Icons.project(args["workspace"], blank(args["kind"])) do
      {:ok, project} ->
        {:ok, project}

      {:error, {:no_project, name}} ->
        {:error,
         "there is no listed repository or named workspace called #{name}; list_repos " <>
           "names the repositories"}

      {:error, {:ambiguous_project, name}} ->
        {:error, "#{name} is both a repository and a named workspace: give kind, repo or named"}

      {:error, :invalid_project} ->
        {:error, "kind must be repo or named"}
    end
  end

  defp source(args) do
    image = blank(args["image"])
    attachment = blank(args["attachment"])
    detect = args["detect"]

    case {image, attachment, detect} do
      {nil, nil, true} ->
        {:ok, :detect}

      {image, nil, d} when is_binary(image) and d in [nil, false] ->
        {:ok, image, nil}

      {nil, attachment, d} when is_binary(attachment) and d in [nil, false] ->
        {:ok, nil, attachment}

      {nil, nil, d} when d in [nil, false] ->
        {:error, "give one of image, attachment and detect: true"}

      _several ->
        {:error, "give only one of image, attachment and detect"}
    end
  end

  defp read(caller, image, attachment) do
    case Icons.read_source(caller, image, attachment) do
      {:ok, bytes, origin} -> {:ok, bytes, origin}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  defp set(kind, name, bytes, origin) do
    case Icons.set(kind, name, bytes, origin) do
      {:ok, icon} -> {:ok, icon}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  defp refusal({:invalid_icon, text}),
    do: "that picture cannot be an icon, and nothing changed: " <> text

  defp refusal({:unknown_attachments, ids}),
    do:
      "#{Enum.join(ids, ", ")} is not the id of a file the user attached in this " <>
        "conversation. Use the id from the joseph-attachments block, unchanged."

  defp refusal({:attachments_gone, names}),
    do: "#{Enum.join(names, ", ")} is no longer on the server. Ask the user to attach it again."

  defp refusal(:invalid_attachments),
    do: "attachment must be an id, as the joseph-attachments block gives it"

  defp refusal(:one_source), do: "give only one of image and attachment"
  defp refusal(other), do: inspect(other)

  defp answer(%Icon{} = icon) do
    %{
      workspace: icon.name,
      kind: icon.kind,
      icon: %{
        type: icon.type,
        width: icon.width,
        height: icon.height,
        source: icon.source,
        from: icon.origin
      }
    }
  end

  defp blank(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp blank(_value), do: nil
end
