defmodule WardmastWeb.AuthPolicyTest do
  # Not async: flips app env and shares the lockout table.
  use WardmastWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias WardmastWeb.AuthLockout
  alias WardmastWeb.AuthPolicy
  alias WardmastWeb.DashboardAuth.Default

  defp configure(opts) do
    previous = Application.get_env(:wardmast_web, AuthPolicy)
    Application.put_env(:wardmast_web, AuthPolicy, opts)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:wardmast_web, AuthPolicy, previous),
        else: Application.delete_env(:wardmast_web, AuthPolicy)
    end)
  end

  defp idle_session(seconds) do
    session = Default.grant_session("token", "operator")

    update_in(
      session,
      ["dashboard_auth"],
      &Map.put(&1, "seen", System.system_time(:second) - seconds)
    )
  end

  test "defaults keep today's behaviour" do
    assert AuthPolicy.idle_timeout() == nil
    assert AuthPolicy.max_age() == 7 * 86_400
    assert AuthPolicy.lockout() == nil
    assert AuthPolicy.banner() == nil
    # an hour idle is fine with no timeout
    assert {:ok, _} = Default.authenticate_session(idle_session(3600))
  end

  describe "idle timeout" do
    setup do
      configure(idle_timeout: 900)
    end

    test "a session idle past it is rejected on the next request" do
      conn = Plug.Test.init_test_session(build_conn(), idle_session(901))
      assert redirected_to(get(conn, "/")) == "/login"
    end

    test "a session idle past it is rejected on LiveView mount/reconnect" do
      conn = Plug.Test.init_test_session(build_conn(), idle_session(901))
      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/")

      assert {:halt, %{redirected: {:redirect, %{to: "/login"}}}} =
               WardmastWeb.LiveHooks.on_mount(
                 :dashboard_auth,
                 %{},
                 idle_session(901),
                 %Phoenix.LiveView.Socket{}
               )
    end

    test "an active session is accepted and its activity stamp is refreshed" do
      conn = Plug.Test.init_test_session(build_conn(), idle_session(100))
      conn = get(conn, "/login")
      assert html_response(conn, 200)

      conn = Plug.Test.init_test_session(build_conn(), idle_session(100))
      conn = get(conn, "/about")
      assert conn.status == 200
      seen = get_session(conn, "dashboard_auth")["seen"]
      assert System.system_time(:second) - seen < 5
    end
  end

  test "an absolute max_age shorter than the default expires a session" do
    configure(max_age: 60)
    session = Default.grant_session("token", "operator")
    session = update_in(session, ["dashboard_auth", "at"], &(&1 - 61))
    assert Default.authenticate_session(session) == :error
  end

  describe "token default ttl" do
    test "a token past its TTL is refused" do
      Application.put_env(
        :wardmast,
        Wardmast.MCP,
        Keyword.put(Application.get_env(:wardmast, Wardmast.MCP, []), :token_default_ttl, -1)
      )

      on_exit(fn ->
        Application.put_env(
          :wardmast,
          Wardmast.MCP,
          Keyword.delete(Application.get_env(:wardmast, Wardmast.MCP, []), :token_default_ttl)
        )
      end)

      token = Wardmast.MCP.Scope.mint_coordinator(nil)
      assert {:error, :expired} = Wardmast.MCP.Scope.from_token(token)

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> token)
        |> get("/api/issues")

      assert json_response(conn, 401)
    end
  end

  describe "lockout" do
    setup do
      configure(lockout_max_attempts: 3, lockout_window: 60, lockout_duration: 600)
      key = "ip:test-#{System.unique_integer([:positive])}"
      on_exit(fn -> AuthLockout.clear(key) end)
      {:ok, key: key}
    end

    test "N failures lock out and write an audit event", %{key: key} do
      ref = make_ref()
      parent = self()

      :telemetry.attach(
        "lockout-#{inspect(ref)}",
        [:wardmast_web, :auth, :lockout],
        fn _e, _m, meta, _ -> send(parent, {:lockout, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("lockout-#{inspect(ref)}") end)

      log =
        capture_log(fn ->
          AuthLockout.record_failure(key)
          AuthLockout.record_failure(key)
          assert AuthLockout.locked?(key) == nil
          AuthLockout.record_failure(key)
        end)

      assert AuthLockout.locked?(key) in 1..600
      assert log =~ "auth lockout"
      assert_receive {:lockout, %{key: ^key, attempts: 3, duration: 600}}
    end

    test "bad login attempts from one source are refused with 429 once locked" do
      conn0 = %{build_conn() | remote_ip: {10, 9, 8, 7}}
      key = AuthLockout.source_key(conn0)
      on_exit(fn -> AuthLockout.clear(key) end)

      for _ <- 1..3 do
        conn = post(conn0, "/login", %{"token" => "bogus"})
        assert redirected_to(conn) == "/login"
      end

      assert post(conn0, "/login", %{"token" => "bogus"}).status == 429
    end

    test "bad bearer tokens from one source lock the API" do
      conn0 = %{build_conn() | remote_ip: {10, 9, 8, 6}}
      key = AuthLockout.source_key(conn0)
      on_exit(fn -> AuthLockout.clear(key) end)

      for _ <- 1..3 do
        conn = conn0 |> put_req_header("authorization", "Bearer nope") |> get("/api/issues")
        assert json_response(conn, 401)
      end

      conn = conn0 |> put_req_header("authorization", "Bearer nope") |> get("/api/issues")
      assert conn.status == 429
    end
  end

  describe "system-use banner" do
    test "renders before sign-in when configured" do
      configure(banner: "Authorized use only.")
      html = build_conn() |> get("/login") |> html_response(200)
      assert html =~ "Authorized use only."
      assert html =~ ~s(id="system-use-banner")
    end

    test "absent by default" do
      refute build_conn() |> get("/login") |> html_response(200) =~ "system-use-banner"
    end
  end
end
