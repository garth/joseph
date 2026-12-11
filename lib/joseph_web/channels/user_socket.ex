defmodule JosephWeb.UserSocket do
  @moduledoc """
  The socket for what LiveView does not carry: the terminal's byte stream
  and dictation's audio. A channel checks the token it is given when it
  is joined.
  """

  use Phoenix.Socket

  channel "terminal:*", JosephWeb.TerminalChannel
  channel "dictation:*", JosephWeb.DictationChannel

  @impl true
  def connect(_params, socket, _connect_info), do: {:ok, socket}

  @impl true
  def id(_socket), do: nil
end
