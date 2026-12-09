defmodule JosephWeb.TerminalChannel do
  @moduledoc """
  One browser's view of a session's terminal (`Joseph.Terminal`).

  The topic is `terminal:<session id>`. Joining takes the token the
  session page was rendered with and an ID the browser chose for itself.
  The reply carries a snapshot of the screen; output follows as `output`
  messages. Bytes travel as Base64, because a chunk of output can end in
  the middle of a character.

  Text a program in the terminal has copied arrives as a `clipboard`
  message, for the page to put on the browser's clipboard. The page sends
  what the user pastes as `paste`. There is no message that asks the page
  for its clipboard.

  The reply also says how many windows are attached (`clients`), and a
  `clients` message says so again whenever that changes. The page shows
  the take-control lock only while there is more than one.
  """

  use JosephWeb, :channel

  alias Joseph.Terminal

  @salt "terminal"
  @max_age 86_400

  @doc "The token a page needs to join the terminal of `session_id`."
  def token(session_id), do: Phoenix.Token.sign(JosephWeb.Endpoint, @salt, session_id)

  @impl true
  def join("terminal:" <> session_id, %{"token" => token, "client" => client}, socket)
      when is_binary(client) and client != "" do
    with {:ok, ^session_id} <-
           Phoenix.Token.verify(JosephWeb.Endpoint, @salt, token, max_age: @max_age),
         {:ok, terminal} <- Terminal.attach(session_id, client) do
      reply = %{
        snapshot: Base.encode64(terminal.snapshot),
        cols: terminal.cols,
        rows: terminal.rows,
        controller: terminal.controller,
        clients: terminal.clients
      }

      {:ok, reply, assign(socket, session_id: session_id, client: client)}
    else
      {:error, :not_running} -> {:error, %{reason: "not_running"}}
      _ -> {:error, %{reason: "unauthorised"}}
    end
  end

  def join(_topic, _params, _socket), do: {:error, %{reason: "unauthorised"}}

  @impl true
  def handle_in("input", %{"data" => data}, socket) when is_binary(data) do
    answer(Terminal.input(socket.assigns.session_id, socket.assigns.client, data), socket)
  end

  def handle_in("paste", %{"text" => text}, socket) when is_binary(text) do
    answer(Terminal.paste(socket.assigns.session_id, socket.assigns.client, text), socket)
  end

  def handle_in("resize", %{"cols" => cols, "rows" => rows}, socket)
      when is_integer(cols) and is_integer(rows) do
    answer(Terminal.resize(socket.assigns.session_id, socket.assigns.client, cols, rows), socket)
  end

  def handle_in("take_control", _params, socket) do
    answer(Terminal.take_control(socket.assigns.session_id, socket.assigns.client), socket)
  end

  def handle_in("release_control", _params, socket) do
    answer(Terminal.release_control(socket.assigns.session_id, socket.assigns.client), socket)
  end

  def handle_in(_event, _params, socket), do: {:reply, {:error, %{reason: "bad_request"}}, socket}

  @impl true
  def handle_info({:terminal_output, _id, bytes}, socket) do
    push(socket, "output", %{data: Base.encode64(bytes)})
    {:noreply, socket}
  end

  def handle_info({:terminal_resized, _id, cols, rows}, socket) do
    push(socket, "resized", %{cols: cols, rows: rows})
    {:noreply, socket}
  end

  def handle_info({:terminal_control, _id, controller}, socket) do
    push(socket, "control", %{controller: controller})
    {:noreply, socket}
  end

  def handle_info({:terminal_clients, _id, count}, socket) do
    push(socket, "clients", %{count: count})
    {:noreply, socket}
  end

  def handle_info({:terminal_clipboard, _id, text}, socket) do
    push(socket, "clipboard", %{text: text})
    {:noreply, socket}
  end

  def handle_info({:terminal_clipboard_refused, _id, reason}, socket) do
    push(socket, "clipboard_refused", %{reason: reason})
    {:noreply, socket}
  end

  def handle_info({:terminal_closed, _id}, socket) do
    push(socket, "closed", %{})
    {:stop, :normal, socket}
  end

  defp answer(:ok, socket), do: {:reply, :ok, socket}
  defp answer({:error, reason}, socket), do: {:reply, {:error, %{reason: reason}}, socket}
end
