defmodule JosephWeb.UserSocket do
  @moduledoc """
  The socket for what LiveView does not carry: the terminal's byte stream
  and dictation's audio.

  Anyone may open the socket, and with it alone can do nothing. Each
  channel takes a token that names the device it was made for, checks
  that the device is still logged in when it is joined, and closes when
  the device is logged out.
  """

  use Phoenix.Socket

  channel "terminal:*", JosephWeb.TerminalChannel
  channel "dictation:*", JosephWeb.DictationChannel

  @impl true
  def connect(_params, socket, _connect_info), do: {:ok, socket}

  @impl true
  def id(_socket), do: nil
end
