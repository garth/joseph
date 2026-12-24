defmodule JosephWeb.LoginController do
  @moduledoc """
  Logging in and out, by password, by login link, or by the code that
  comes with a link. A login link is shown first and only used when the
  person presses the button, so a program that fetches the address to
  preview it does not spend the link.

  The login page can also read the QR code from `joseph login` with the
  device's camera (`assets/js/login_scan.js`). What it reads arrives as a
  typed code does, at `code/2`. That page is the only one whose
  Permissions-Policy lets it use the camera.
  """

  use JosephWeb, :controller

  alias Joseph.Auth
  alias JosephWeb.Auth, as: WebAuth

  # The actions that show the login page, with or without an error.
  plug :allow_camera when action in [:new, :create, :code]

  def new(conn, _params) do
    render(conn, :new, password?: Auth.password_set?(), error: nil, code_error: nil)
  end

  def create(conn, %{"login" => %{"password" => password}}) when is_binary(password) do
    case Auth.log_in_with_password(password, WebAuth.device_name(conn)) do
      {:ok, device, token} ->
        WebAuth.log_in(conn, device, token)

      {:error, :invalid} ->
        failed(conn, "That is not the password.")

      {:error, reason} ->
        failed(conn, WebAuth.held_off_message(reason, "passwords"), :password, reason)
    end
  end

  def create(conn, _params), do: failed(conn, "Enter the password.")

  def link(conn, %{"token" => token}) do
    conn
    # The page's address holds the token, and the browser would send it as
    # the `Referer` of every file the page loads, which a proxy can log.
    |> put_resp_header("referrer-policy", "strict-origin")
    |> render(:confirm, token: token, valid?: Auth.login_link_valid?(token))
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

      {:error, reason} ->
        failed(conn, WebAuth.held_off_message(reason, "tries"), :code, reason)
    end
  end

  def code(conn, _params), do: failed(conn, "Enter the code.", :code)

  def delete(conn, _params), do: WebAuth.log_out(conn)

  defp allow_camera(conn, _opts) do
    put_resp_header(conn, "permissions-policy", "camera=(self)")
  end

  # `field` is the form the message belongs to: the password or the code.
  # A throttle that did not answer is the server's fault, not the
  # person's, so it is a 503.
  defp failed(conn, message, field \\ :password, reason \\ :invalid) do
    conn
    |> put_status(if reason == :unavailable, do: :service_unavailable, else: :unauthorized)
    |> render(:new,
      password?: Auth.password_set?(),
      error: field == :password && message,
      code_error: field == :code && message
    )
  end
end
