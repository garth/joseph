defmodule Joseph.PushHosts do
  @moduledoc """
  Looks up the push services of the tests, in place of the DNS
  (`config :joseph, :push_resolver`). Every host has a public address,
  except those a test names after what is wrong with them.
  """

  def resolve("inside." <> _), do: {:ok, [{93, 184, 216, 34}, {192, 168, 1, 10}]}
  def resolve("unknown." <> _), do: {:error, :nxdomain}
  def resolve(_host), do: {:ok, [{93, 184, 216, 34}]}
end
