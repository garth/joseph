defmodule JosephWeb.LoginController do
  @moduledoc """
  Logging in and out, by password, by login link, or by the code that
  comes with a link. A login link is shown first and only used when the
  person presses the button, so a program that fetches the address to
  preview it does not spend the link.
  """

  use JosephWeb, :controller

  alias Joseph.Auth
  alias JosephWeb.Auth, as: WebAuth

  def new(conn, _params) do
    render(conn, :new, password?: Auth.password_set?(), error: nil, code_error: nil)
  end

  def create(conn, %{"login" => %{"password" => password}}) when is_binary(password) do
    case Auth.log_in_with_password(password, WebAuth.device_name(conn)) do
      {:ok, device, token} ->
        WebAuth.log_in(conn, device, token)

      {:error, :invalid} ->
        failed(conn, "That is not the password.")

      {:error, {:wait, seconds}} ->
        failed(conn, "Too many wrong passwords. Try again in #{wait(seconds)}.")
    end
  end

  def create(conn, _params), do: failed(conn, "Enter the password.")

  def link(conn, %{"token" => token}) do
    render(conn, :confirm, token: token, valid?: Auth.login_link_valid?(token))
  end

  def redeem(conn, %{"login" => %{"token" => token}}) when is_binary(token) do
    case Auth.redeem_login_link(token, WebAuth.device_name(conn)) do
      {:ok, device, device_token} -> WebAuth.log_in(conn, device, device_token)
      {:error, :invalid} -> render(conn, :confirm, token: token, valid?: false)
    end
  end

  def code(conn, %{"login" => %{"code" => code}}) when is_binary(code) do
    case Auth.log_in_with_code(code, WebAuth.device_name(conn)) do
      {:ok, device, token} ->
        WebAuth.log_in(conn, device, token)

      {:error, :invalid} ->
        failed(conn, "That code does not work. Run joseph login for a new one.", :code)

      {:error, {:wait, seconds}} ->
        failed(conn, "Too many wrong tries. Try again in #{wait(seconds)}.", :code)
    end
  end

  def code(conn, _params), do: failed(conn, "Enter the code.", :code)

  def delete(conn, _params), do: WebAuth.log_out(conn)

  # `field` is the form the message belongs to: the password or the code.
  defp failed(conn, message, field \\ :password) do
    conn
    |> put_status(:unauthorized)
    |> render(:new,
      password?: Auth.password_set?(),
      error: field == :password && message,
      code_error: field == :code && message
    )
  end

  defp wait(seconds) when seconds < 90, do: "#{seconds} seconds"
  defp wait(seconds), do: "#{div(seconds + 59, 60)} minutes"
end
