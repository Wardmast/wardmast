defmodule WardmastWeb.CspTest do
  use WardmastWeb.ConnCase, async: false

  test "CSP header drops fonts.googleapis.com and fonts.gstatic.com regardless of boundary_mode",
       %{
         conn: conn
       } do
    for boundary <- [false, true] do
      prev = Application.get_env(:wardmast, :boundary_mode)
      Application.put_env(:wardmast, :boundary_mode, boundary)

      try do
        conn = get(conn, "/login")
        assert [csp] = get_resp_header(conn, "content-security-policy")
        refute csp =~ "fonts.googleapis.com"
        refute csp =~ "fonts.gstatic.com"
        assert csp =~ "font-src 'self' data:"
        assert csp =~ "style-src 'self' 'unsafe-inline'"
      after
        if prev == nil,
          do: Application.delete_env(:wardmast, :boundary_mode),
          else: Application.put_env(:wardmast, :boundary_mode, prev)
      end
    end
  end

  test "bundled Geist and Geist Mono woff2 fonts are served locally", %{conn: conn} do
    for path <- [
          "/fonts/geist-latin-wght-normal.woff2",
          "/fonts/geist-mono-latin-wght-normal.woff2"
        ] do
      resp = get(conn, path)
      assert resp.status == 200
      assert byte_size(resp.resp_body) > 1000
    end
  end
end
