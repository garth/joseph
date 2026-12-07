defmodule Joseph.Repo do
  use Ecto.Repo,
    otp_app: :joseph,
    adapter: Ecto.Adapters.SQLite3
end
