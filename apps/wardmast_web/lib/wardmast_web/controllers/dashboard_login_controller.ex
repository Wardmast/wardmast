defmodule WardmastWeb.DashboardLoginController do
  @moduledoc """
  The login page for `WardmastWeb.DashboardAuth.Default` (bd-3gycsz).

  `GET /login?token=…` only *renders a confirmation form*; redeeming happens on
  `POST /login`, so a link previewer or prefetch that fetches the URL cannot
  burn the one-time token.
  """
  use WardmastWeb, :controller

  alias WardmastWeb.AuthLockout
  alias WardmastWeb.DashboardAuth.Default
  alias WardmastWeb.DashboardAuth.LoginTokens

  def show(conn, params) do
    token = if is_binary(params["token"]), do: params["token"], else: nil
    render(conn, :show, token: token, banner: WardmastWeb.AuthPolicy.banner(), layout: false)
  end

  def create(conn, %{"token" => token}) do
    key = AuthLockout.source_key(conn)

    case AuthLockout.locked?(key) do
      nil -> redeem(conn, token, key)
      left -> locked(conn, left)
    end
  end

  def create(conn, _params), do: redirect(conn, to: "/login")

  defp redeem(conn, token, key) do
    case LoginTokens.consume(token) do
      {:ok, _} ->
        AuthLockout.clear(key)
        conn |> Default.put_token_grant("operator") |> redirect(to: "/")

      :error ->
        AuthLockout.record_failure(key, source: "dashboard login")

        conn
        |> put_flash(:error, "That login link is invalid, expired or already used.")
        |> redirect(to: "/login")
    end
  end

  defp locked(conn, seconds) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(seconds))
    |> put_status(429)
    |> text("Too many failed sign-in attempts. Try again in #{seconds} seconds.")
  end

  def delete(conn, _params), do: conn |> Default.revoke() |> redirect(to: "/login")
end
