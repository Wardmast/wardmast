defmodule WardmastWeb.NodeCredentialTest do
  @moduledoc """
  SI9 (`docs/design/remote-workers.md` §21.3.3): `PUT /nodes/runs/:run/credentials/codex`,
  the route a node carries a Codex run's rotated login back through, over the real router,
  `NodeAuth`, `Nodes.Session` (its credential grant, on an injected clock) and
  `Nodes.CredentialSync` (staging, then the unchanged `AuthSync.sync/2`).

  The acceptance of SI9: the grant survives the run's exit, cancel, owner death, quiesce and
  a primary restart for 30 minutes and is then refused; an oversize body is refused; an
  upload without a grant is refused; AuthSync's trust rules decide what is adopted.
  """
  use WardmastWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import WardmastWeb.NodeFixtures

  alias Wardmast.Nodes
  alias Wardmast.Nodes.{RateLimit, Registry, Session}
  alias Wardmast.Workers.Run

  @moduletag :tmp_dir
  @moduletag :capture_log
  @version "1.2.3"
  @run "run-1"
  @ttl_s 30 * 60

  setup %{tmp_dir: tmp} do
    use_data_home!(Path.join(tmp, "data"))
    RateLimit.reset()
    put_env!(:node_primary_version, @version)

    source_home = Path.join(tmp, "operator-codex")
    File.mkdir_p!(source_home)
    put_env!(:worker_codex_source_home, source_home)
    source = Path.join(source_home, "auth.json")
    seeded = auth("rt-0", ago(3600))
    File.write!(source, seeded)

    mirror = Path.join(tmp, "run-tmp/codex-home/auth.json")
    File.mkdir_p!(Path.dirname(mirror))
    File.write!(mirror, seeded)

    # Not linked: the test process owns the runs, and the session answers its exit by
    # reading the clock.
    {:ok, clock} = Agent.start(fn -> 1_000_000 end)

    on_exit(fn ->
      for {pid, _} <- Registry.list(),
          do: Wardmast.ProcessTeardown.stop_child(Wardmast.Nodes.SessionSupervisor, pid)

      Agent.stop(clock)
    end)

    %{node: node, credential: credential} = enroll!("cred-node")
    %{node: other, credential: other_credential} = enroll!("other-node")
    node = Nodes.get_node(node.id)
    other = Nodes.get_node(other.id)

    {:ok, %{pid: pid}} = attach!(node, clock)
    {:ok, _} = attach!(other, clock)
    grant = %{provider: "codex", source: source, mirror: mirror}
    place!(pid, @run, self(), credential: grant)

    %{
      node: node,
      pid: pid,
      clock: clock,
      source: source,
      mirror: mirror,
      seeded: seeded,
      grant: grant,
      auth: auth_header(credential),
      other_auth: auth_header(other_credential)
    }
  end

  defp put_env!(key, value) do
    previous = Application.fetch_env(:wardmast, key)
    Application.put_env(:wardmast, key, value)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:wardmast, key, v)
        :error -> Application.delete_env(:wardmast, key)
      end
    end)
  end

  defp auth(refresh, last_refresh, account \\ "acct") do
    Jason.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => "id",
        "access_token" => "access-" <> refresh,
        "refresh_token" => refresh,
        "account_id" => account
      },
      "last_refresh" => last_refresh
    })
  end

  defp ago(seconds),
    do: DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.to_iso8601()

  defp enroll!(name) do
    {:ok, %{token: token}} = Nodes.mint_join_token([name: name], "operator:test")
    {:ok, resp} = Nodes.redeem_join_token(token)
    resp
  end

  defp attach!(node, clock) do
    Registry.attach(
      node,
      self(),
      %{
        "agent_version" => @version,
        "proto" => 1,
        "arch" => "x86_64",
        "caps" => %{"backend" => "podman", "run_hold" => "quiesce"},
        "capacity" => %{"cpus" => 8, "mem_total" => 16_000_000_000, "suggestion" => 4},
        "runs" => []
      },
      clock: fn -> Agent.get(clock, & &1) end,
      tick_ms: :infinity
    )
  end

  defp place!(pid, run, owner, opts) do
    task = Task.async(fn -> Session.assign(pid, run, %{"run" => run}, owner, opts) end)
    assert_receive {:node_session, {:push, "assign", %{"run" => ^run}}}
    Session.node_event(pid, "run.ready", %{"run" => run})
    assert {:ok, handle} = Task.await(task)
    handle
  end

  # A node event is a cast: applied (and its clock read) once a later call returns.
  defp event!(pid, event, payload) do
    Session.node_event(pid, event, payload)
    _ = Session.snapshot(pid)
    :ok
  end

  defp advance(clock, seconds), do: Agent.update(clock, &(&1 + seconds * 1000))

  defp auth_header(credential), do: [{"authorization", "Bearer #{credential}"}]

  defp request(method, path, headers, body) do
    headers
    |> Enum.reduce(Phoenix.ConnTest.build_conn(), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> Phoenix.ConnTest.dispatch(@endpoint, method, path, body)
  end

  defp upload(run, headers, body) do
    request(
      :put,
      "/nodes/runs/#{run}/credentials/codex",
      [
        {"content-type", "application/octet-stream"},
        {"content-length", "#{byte_size(body)}"} | headers
      ],
      body
    )
  end

  describe "a run's own node, under its grant" do
    test "a newer rotation is adopted into the operator's login and the run's mirror", c do
      rotated = auth("rt-1", ago(5))

      conn = upload(@run, c.auth, rotated)

      assert json_response(conn, 200) == %{"result" => "adopted"}
      assert File.read!(c.source) == rotated
      assert File.read!(c.mirror) == rotated
    end

    test "is recorded on the node, never with the login in it", c do
      rotated = auth("rt-SECRET-9f3a", ago(5))

      log = capture_log(fn -> assert upload(@run, c.auth, rotated).status == 200 end)

      refute log =~ "rt-SECRET-9f3a"
      events = Nodes.events(node_id: c.node.id)
      assert event = Enum.find(events, &(&1.kind == :credential_synced))
      assert event.detail["run"] == @run
      assert event.detail["provider"] == "codex"
      assert event.detail["result"] == "adopted"
      refute inspect(events) =~ "rt-SECRET-9f3a"
    end

    # The trust rules are `AuthSync`'s, unchanged: the node is untrusted input to the real login.
    test "AuthSync decides: another account's, an older or a far-future login is superseded",
         c do
      future = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

      for body <- [
            auth("rt-x", ago(5), "other-acct"),
            auth("rt-old", ago(7200)),
            auth("rt-f", future)
          ] do
        assert json_response(upload(@run, c.auth, body), 200) == %{"result" => "superseded"}
      end

      assert File.read!(c.source) == c.seeded
    end

    test "the same login again is unchanged", c do
      assert json_response(upload(@run, c.auth, c.seeded), 200) == %{"result" => "unchanged"}
    end

    test "bytes that are not a login are a 422 and change nothing", c do
      conn = upload(@run, c.auth, "not a login")
      assert %{"error" => %{"result" => "invalid"}} = json_response(conn, 422)
      assert File.read!(c.source) == c.seeded
      assert File.read!(c.mirror) == c.seeded
    end
  end

  describe "refused" do
    test "an upload without a grant: another node's run, an unknown run, a run with none",
         c do
      place!(c.pid, "run-claude", self(), [])
      rotated = auth("rt-1", ago(5))

      assert upload(@run, c.other_auth, rotated).status == 404
      assert upload("nope", c.auth, rotated).status == 404
      assert upload("run-claude", c.auth, rotated).status == 404
      assert upload("..%2F..%2Fx", c.auth, rotated).status == 404
      assert File.read!(c.source) == c.seeded
    end

    test "with no node credential at all", c do
      assert upload(@run, [], auth("rt-1", ago(5))).status == 401
      assert File.read!(c.source) == c.seeded
    end

    test "an oversize body: declared over 64 KiB, or larger than it declared", c do
      huge = auth("rt-1", ago(5)) <> String.duplicate(" ", 65_536)

      assert upload(@run, c.auth, huge).status == 413

      conn =
        request(
          :put,
          "/nodes/runs/#{@run}/credentials/codex",
          [
            {"content-type", "application/octet-stream"},
            {"content-length", "100"} | c.auth
          ],
          huge
        )

      assert conn.status in [400, 413]
      assert File.read!(c.source) == c.seeded
      assert File.read!(c.mirror) == c.seeded
    end

    test "no Content-Length", c do
      conn =
        request(
          :put,
          "/nodes/runs/#{@run}/credentials/codex",
          [{"content-type", "application/octet-stream"} | c.auth],
          auth("rt-1", ago(5))
        )

      assert conn.status == 411
    end

    test "anything but the raw bytes (a JSON body would be parsed, not carried)", c do
      rotated = auth("rt-1", ago(5))

      conn =
        request(
          :put,
          "/nodes/runs/#{@run}/credentials/codex",
          [
            {"content-type", "application/json"},
            {"content-length", "#{byte_size(rotated)}"} | c.auth
          ],
          rotated
        )

      assert conn.status == 415
      assert File.read!(c.source) == c.seeded
    end
  end

  describe "the grant outlives the run's end by 30 minutes, then is refused" do
    defp held_for_ttl(c, run, already_s \\ 0) do
      advance(c.clock, @ttl_s - already_s - 1)
      assert json_response(upload(run, c.auth, auth("rt-1", ago(5))), 200)["result"] == "adopted"
      advance(c.clock, 2)
      assert upload(run, c.auth, auth("rt-2", ago(1))).status == 404
    end

    test "exit", c do
      event!(c.pid, "exit", %{"run" => @run, "status" => 0, "size" => 0})
      held_for_ttl(c, @run)
    end

    test "cancel", c do
      Session.cancel_run(c.pid, @run, "stop")
      assert_receive {:node_session, {:push, "cancel", %{"run" => @run}}}
      held_for_ttl(c, @run)
    end

    test "quiesce", c do
      event!(c.pid, "retained", %{"run" => @run, "task" => "bd-cred"})
      held_for_ttl(c, @run)
    end

    test "owner death: staged on its own, the dead Worker's mirror left alone", c do
      owner = spawn(fn -> Process.sleep(:infinity) end)
      place!(c.pid, "run-2", owner, credential: c.grant)

      ref = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
      assert_receive {:node_session, {:push, "cancel", %{"run" => "run-2"}}}

      rotated = auth("rt-1", ago(5))
      assert json_response(upload("run-2", c.auth, rotated), 200) == %{"result" => "adopted"}
      assert File.read!(c.source) == rotated
      assert File.read!(c.mirror) == c.seeded

      advance(c.clock, @ttl_s + 1)
      assert upload("run-2", c.auth, auth("rt-2", ago(1))).status == 404
    end

    test "a primary restart: the fresh session re-makes it from the run row", c do
      row =
        Ash.create!(Run, %{
          node_id: c.node.id,
          task_id: "bd-cred",
          base_task_id: "bd-cred",
          repo: "trib/repo",
          kind: :implement,
          provider: "codex",
          state: :working,
          started_at: DateTime.utc_now()
        })

      ref = Process.monitor(c.pid)
      Wardmast.ProcessTeardown.stop_child(Wardmast.Nodes.SessionSupervisor, c.pid)
      assert_receive {:DOWN, ^ref, :process, _, _}
      # the old session's grants went with it
      assert upload(@run, c.auth, auth("rt-1", ago(5))).status == 404

      {:ok, %{pid: fresh}} = attach!(c.node, c.clock)
      held_for_ttl(%{c | pid: fresh}, row.id)
    end
  end
end
