defmodule JosephWeb.EditorProxy.Error do
  @moduledoc """
  Raised when the editor's answer stops part way through a response that
  has already begun, so that the connection is dropped and the browser
  does not take a file cut short as a whole one.
  """

  defexception [:message]
end
