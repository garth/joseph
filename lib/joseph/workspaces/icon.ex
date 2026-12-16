defmodule Joseph.Workspaces.Icon do
  @moduledoc """
  The icon of a project (`Joseph.Workspaces.Icons`): a listed repository
  (`kind` `repo`) or a named workspace (`kind` `named`), by its `name`.

  `type` is the image's type as `Joseph.Workspaces.IconImage` told it from
  the bytes in `data`, and `sha256` their digest. `source` says how the
  icon came: `detected` (the project's own favicon, found by
  `Joseph.Workspaces.IconFinder`), `chosen` (an image the user chose,
  through Joseph) or `cleared` (the user took the icon away; such a row
  has no `type` or `data`, and keeps a favicon from being put back).
  `origin` says where the bytes came from, for people: a path in the
  project, a files area's address or an attachment's name.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "workspace_icons" do
    field :kind, :string
    field :name, :string
    field :type, :string
    field :data, :binary
    field :width, :integer
    field :height, :integer
    field :sha256, :string
    field :source, :string
    field :origin, :string

    timestamps(type: :utc_datetime_usec)
  end
end
