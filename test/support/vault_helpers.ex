defmodule Joseph.VaultHelpers do
  @moduledoc """
  A vault of the test's own. Every test that reads the vault's schedules
  shares one folder otherwise, so a schedule a test leaves behind is found
  by the next: `Joseph.SchedulesTest` once found a "deploy" that another
  test had made. Use it as `setup :own_vault`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc """
  Points the vault at a new folder for this test, with the schedules read
  from it, and puts the old one back after. Returns `%{vault: path}`.
  """
  def own_vault(_context \\ %{}) do
    paths = Application.fetch_env!(:joseph, :paths)

    vault =
      Path.join(System.tmp_dir!(), "joseph-vault-#{System.unique_integer([:positive])}")

    Application.put_env(:joseph, :paths, Keyword.put(paths, :vault, vault))
    Joseph.Schedules.reload()

    on_exit(fn ->
      Application.put_env(:joseph, :paths, paths)
      File.rm_rf!(vault)
      Joseph.Schedules.reload()
    end)

    %{vault: vault}
  end
end
