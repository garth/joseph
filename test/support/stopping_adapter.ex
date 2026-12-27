defmodule Joseph.StoppingAdapter do
  @moduledoc """
  Plug's test connection, except that each piece of a chunked answer is
  sent to the test process as `{:piece, data}`, and a function is called
  after the first one: something that happens half way through an answer.
  """

  @behaviour Plug.Conn.Adapter

  @doc "`conn`, a test connection, with `after_first` called once a piece has gone."
  def wrap(%Plug.Conn{adapter: {Plug.Adapters.Test.Conn = real, state}} = conn, after_first),
    do: %{conn | adapter: {__MODULE__, {real, state, after_first}}}

  @impl true
  def chunk({real, state, after_first}, body) do
    send(self(), {:piece, IO.iodata_to_binary(body)})
    after_first.()
    {:ok, sent, state} = real.chunk(state, body)
    {:ok, sent, {real, state, fn -> :ok end}}
  end

  @impl true
  def read_req_body({real, state, after_first}, opts) do
    {result, body, state} = real.read_req_body(state, opts)
    {result, body, {real, state, after_first}}
  end

  @impl true
  def send_chunked({real, state, after_first}, status, headers) do
    {:ok, body, state} = real.send_chunked(state, status, headers)
    {:ok, body, {real, state, after_first}}
  end

  @impl true
  def send_resp({real, state, after_first}, status, headers, body) do
    {:ok, body, state} = real.send_resp(state, status, headers, body)
    {:ok, body, {real, state, after_first}}
  end

  @impl true
  def send_file({real, state, after_first}, status, headers, path, offset, length) do
    {:ok, body, state} = real.send_file(state, status, headers, path, offset, length)
    {:ok, body, {real, state, after_first}}
  end

  @impl true
  def inform(_state, _status, _headers), do: {:error, :not_supported}

  @impl true
  def upgrade(_state, _protocol, _opts), do: {:error, :not_supported}

  @impl true
  def get_peer_data({real, state, _}), do: real.get_peer_data(state)

  @impl true
  def get_http_protocol({real, state, _}), do: real.get_http_protocol(state)
end
