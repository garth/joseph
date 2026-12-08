defmodule Joseph.Repo.Migrations.AddCodeToLoginLinks do
  use Ecto.Migration

  def change do
    # The short code that can be typed in place of opening the link.
    alter table(:login_links) do
      add :code_hash, :string
    end

    create index(:login_links, [:code_hash])
  end
end
