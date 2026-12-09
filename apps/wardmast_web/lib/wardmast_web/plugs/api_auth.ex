defmodule WardmastWeb.Plugs.ApiAuth do
  @moduledoc """
  Token authentication and per-route authorization for the `/api` pipeline.

  Every `/api` request needs an `Authorization: Bearer <token>` (the signed
  MCP scope token the `/mcp` endpoint uses), unless `WardmastWeb.ApiPolicy`
  classifies its route `:anonymous` (bd-asawcq). Loopback is not an
  identity: every worker runs on this host as the operator's own Unix user,
  so before this a plain `curl` from any of them was coordinator-equivalent
  on every route. Now:

    * no `Authorization` header, from loopback → only `:anonymous` routes
      (`GET /api/version`, `GET /api/server/migrations`); anything else 401.
      `WardmastWeb.Loopback` owns which addresses count, shared with
      `WardmastWeb.SessionSocket`;
    * no header, from anywhere else → 401, whatever the route;
    * a header that is present but expired, revoked or malformed → 401, on
      loopback exactly like off it. It is never downgraded to anonymous: a
      session's own `arb` authenticates with its own token (bd-5b5hq7), and a
      revoked one must not quietly turn into a different identity;
    * a valid token whose tier or scope the route's policy refuses → 403
      (`WardmastWeb.ApiPolicy.authorize/3`).

  Errors use the one API error shape, `%{"error" => %{"type", "message", "details"}}`
  (`WardmastWeb.ErrorResponse`).

  A request that arrived through a jailed worker's Wardmast bridge
  (`WardmastWeb.Plugs.WorkerBridge`, bd-c1qq7l) is authenticated as that
  worker's own `:worker` scope, derived from the connection and the run. Any
  `Authorization` header it carries is ignored, and a run with no usable scope
  gets 401: it is never anonymous loopback.

  The decoded `%Scope{}` is assigned to `conn.assigns[:mcp_scope]` (`nil`
  only on an `:anonymous` route reached without a token), so controllers
  can narrow further — `WardmastWeb.Api.McpController.mint_token/2` caps what
  it mints at the caller's own authority.

  Do NOT trust `X-Forwarded-For` — arbiter binds directly (no reverse proxy)
  so `conn.remote_ip` is always the real peer.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias Wardmast.Guardrails.Events
  alias Wardmast.Guardrails.SelfGrant
  alias Wardmast.MCP.Scope
  alias WardmastWeb.ApiPolicy
  alias WardmastWeb.AuthLockout
  alias WardmastWeb.ErrorResponse
  alias WardmastWeb.Loopback
  alias WardmastWeb.Plugs.WorkerBridge

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{} = conn, _opts) do
    # bd-6i7yzq: a keep-alive connection reuses one process for many requests,
    # so the previous request's actor is cleared before this one is derived.
    Wardmast.Actor.put(nil)

    with {:ok, scope} <- authenticate(conn),
         conn = assign(conn, :mcp_scope, scope),
         # The REST/CLI edge: who the token says is acting (attribution only —
         # the policy check right below is unchanged).
         :ok <- Wardmast.Actor.put(Wardmast.Actor.from_scope(scope)),
         :ok <- audit_self_grant(conn, scope),
         policy = route_policy(conn),
         :ok <- ApiPolicy.authorize(policy, scope, conn.params) do
      audit_research_read(conn, policy, scope)
      conn
    else
      {:error, :unauthenticated, message} -> halt_with(conn, :unauthenticated, message)
      {:error, :forbidden, message} -> halt_with(conn, :forbidden, message)
      {:error, :locked, seconds} -> halt_locked(conn, seconds)
    end
  end

  # G17 (design §6.1): a worker reaching for a token mint, a permission grant
  # or a `guardrails.*` / `permissions` write is a critical guardrail event,
  # whether or not the policy below refuses it. Recording never fails the
  # request. Through a bridge the run is the one the connection is pinned to.
  defp audit_self_grant(%Plug.Conn{} = conn, %Scope{tier: :worker} = scope) do
    if SelfGrant.rest?(conn.method, conn.path_info, conn.params) do
      run_id =
        case WorkerBridge.identity(conn) do
          {run_id, _resolution} -> run_id
          nil -> nil
        end

      Events.record_self_grant(scope, "#{conn.method} #{conn.request_path}", run_id: run_id)
    end

    :ok
  end

  defp audit_self_grant(_conn, _scope), do: :ok

  # bd-6ircwr: a worker reading Wardmast's own data under a `research_read` grant
  # leaves a line per request, next to the `granted` permission event the
  # dispatch recorded (`Wardmast.Worker.ResearchGrant.audit/3`). A coordinator
  # reading the same route is routine and not logged.
  defp audit_research_read(conn, :research_read, %Scope{tier: :worker} = scope) do
    Logger.info(
      "research_read: #{scope.task_id} (workspace #{scope.workspace_id}) " <>
        "#{conn.method} #{conn.request_path}"
    )
  end

  defp audit_research_read(_conn, _policy, _scope), do: :ok

  defp authenticate(%Plug.Conn{remote_ip: remote_ip} = conn) do
    case WorkerBridge.identity(conn) do
      {_run_id, {:ok, %Scope{} = scope}} ->
        {:ok, scope}

      {_run_id, {:error, _reason}} ->
        {:error, :unauthenticated, "Worker bridge identity unavailable or expired"}

      nil ->
        authenticate_presented(conn, remote_ip)
    end
  end

  defp authenticate_presented(conn, remote_ip) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        key = AuthLockout.source_key(conn)

        case AuthLockout.locked?(key) do
          nil -> verify_bearer(String.trim(token), key)
          left -> {:error, :locked, left}
        end

      _ ->
        if Loopback.loopback?(remote_ip),
          do: {:ok, nil},
          else: {:error, :unauthenticated, "Authorization: Bearer <token> required"}
    end
  end

  # A bad bearer counts toward the source's lockout (bd-699lmv); a good one
  # clears it.
  defp verify_bearer(token, key) do
    case Scope.from_token(token) do
      {:ok, scope} ->
        AuthLockout.clear(key)
        {:ok, scope}

      {:error, reason} ->
        AuthLockout.record_failure(key, source: "api bearer")
        {:error, :unauthenticated, bearer_message(reason)}
    end
  end

  defp bearer_message(:expired), do: "Bearer token expired"
  defp bearer_message(:revoked), do: "Bearer token revoked (session ended)"
  defp bearer_message(_), do: "Invalid Bearer token"

  # The pipeline runs after routing, so the matched route's pattern
  # ("/api/issues/:id") is what the policy table is keyed by.
  defp route_policy(%Plug.Conn{} = conn) do
    case Phoenix.Router.route_info(WardmastWeb.Router, conn.method, conn.path_info, conn.host) do
      %{route: route} -> ApiPolicy.policy(verb(conn.method), route)
      :error -> :unclassified
    end
  end

  @verbs %{"GET" => :get, "POST" => :post, "PUT" => :put, "PATCH" => :patch, "DELETE" => :delete}
  defp verb(method), do: Map.get(@verbs, method, :unknown)

  defp halt_locked(conn, seconds) do
    body = %{
      "error" => %{
        "type" => "locked_out",
        "message" => "Too many failed authentication attempts; retry in #{seconds}s",
        "details" => %{"retry_after" => seconds}
      }
    }

    conn
    |> put_resp_header("retry-after", Integer.to_string(seconds))
    |> put_resp_content_type("application/json")
    |> send_resp(429, Jason.encode!(body))
    |> halt()
  end

  defp halt_with(conn, kind, message), do: ErrorResponse.halt_with(conn, kind, message)
end
