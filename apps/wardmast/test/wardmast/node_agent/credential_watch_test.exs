defmodule Wardmast.NodeAgent.CredentialWatchTest do
  @moduledoc """
  SI9a (`docs/design/remote-workers.md` §21.3.3): the agent's half of a Codex run's
  credential carry-back. `CredentialWatch` compares the run's live `auth.json` on the
  tmpfs with the bytes it last delivered or sent, every 5 s, and `PUT`s a change to
  `/nodes/runs/:run/credentials/codex`; it retries what it was not answered for with
  backoff, re-reading the newest bytes each time and keeping no copy of them anywhere
  but the tmpfs file itself; `finish/2` is the last upload of a run's end path.

  The primary is a `Req` plug here (`Wardmast.NodeAgent.Config.req_options`); the route
  itself is `WardmastWeb.NodeCredentialTest`, and the two together are
  `WardmastWeb.RemoteCredentialSyncTest`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Wardmast.NodeAgent.{Config, CredentialWatch, Secrets}

  @marker "RT-SI9A-WATCH-7f3e"

  setup do
    root = Path.join(System.tmp_dir!(), "cw-#{System.unique_integer([:positive])}")
    rt = Path.join(root, "rt")
    disk = Path.join(root, "node-home")
    File.mkdir_p!(rt)
    File.mkdir_p!(disk)
    on_exit(fn -> File.rm_rf!(root) end)

    # Supervised and started before the watches, so it outlives both the test process (a
    # watch whose owner, the test, ends makes its final attempt against it) and every watch.
    primary =
      start_supervised!({Agent, fn -> %{script: [], default: {200, "adopted"}} end},
        id: :primary
      )

    for spec <- CredentialWatch.child_specs(), do: start_supervised!(spec)

    test = self()

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      at = System.monotonic_time(:millisecond)
      send(test, {:put, conn.request_path, Map.new(conn.req_headers), body, at})
      {status, result} = next_answer(primary)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(answer_body(status, result)))
    end

    config = %Config{
      node_home: disk,
      credential: "arbn_cw.secret",
      primary_url: "http://primary.test",
      node_id: "n1",
      req_options: [plug: plug]
    }

    %{root: root, rt: rt, disk: disk, config: config, primary: primary}
  end

  defp next_answer(primary) do
    Agent.get_and_update(primary, fn
      %{script: [next | rest]} = s -> {next, %{s | script: rest}}
      %{script: []} = s -> {s.default, s}
    end)
  end

  defp answer_body(200, result), do: %{result: result}
  defp answer_body(422, _), do: %{error: %{message: "not a login", result: "invalid"}}
  defp answer_body(_status, _), do: %{error: %{message: "no"}}

  # The primary answers `script` in order, then `default`.
  defp primary_answers(primary, script, default \\ {200, "adopted"}),
    do: Agent.update(primary, fn s -> %{s | script: script, default: default} end)

  defp login(refresh, at \\ "2026-12-04T10:00:00Z"),
    do:
      ~s({"auth_mode":"chatgpt","tokens":{"account_id":"acct-1","refresh_token":"#{refresh}"},"last_refresh":"#{at}"})

  # The run's config home on the "tmpfs", made the way `Run` makes it.
  defp home!(rt, run, bytes) do
    {:ok, home} =
      Secrets.write_config_home(run, %{"auth.json" => bytes},
        runtime_dir: rt,
        require_tmpfs: false
      )

    home
  end

  defp start!(ctx, run, delivered, opts \\ []) do
    opts =
      Keyword.merge(
        [
          runtime_dir: ctx.rt,
          provider: "codex",
          delivered: delivered && CredentialWatch.digest(delivered),
          config: ctx.config,
          interval_ms: 50,
          backoff: [base: 40, max: 160, rand: fn _ -> 0 end]
        ],
        opts
      )

    {:ok, pid} = CredentialWatch.start(run, opts)
    pid
  end

  # What the CLI does when it refreshes: a new file beside the old one, renamed over it.
  defp rotate!(home, bytes) do
    tmp = Path.join(home, "auth.json.tmp")
    File.write!(tmp, bytes)
    File.rename!(tmp, Path.join(home, "auth.json"))
  end

  # Every regular file under `dir`, as one string: what a scan of that storage sees.
  defp scan(dir), do: dir |> files() |> Enum.map_join("\n", &File.read!/1)

  # The same, for everything under `dir` but `except`.
  defp scan_outside(dir, except) do
    dir
    |> files()
    |> Enum.reject(&String.starts_with?(&1, except <> "/"))
    |> Enum.map_join("\n", &File.read!/1)
  end

  defp files(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&match?({:ok, %File.Stat{type: :regular}}, File.lstat(&1)))
  end

  defp gone?(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    true
  end

  describe "while the run is live" do
    test "a rotation is PUT to the run's route as raw bytes, with its length and the node credential",
         ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "w1", delivered)
      start!(ctx, "w1", delivered)

      rotated = login(@marker, "2026-12-04T10:05:00Z")
      rotate!(home, rotated)

      assert_receive {:put, "/nodes/runs/w1/credentials/codex", headers, ^rotated, _}, 2_000
      assert headers["content-type"] == "application/octet-stream"
      assert headers["content-length"] == Integer.to_string(byte_size(rotated))
      assert headers["authorization"] == "Bearer arbn_cw.secret"
    end

    test "the bytes it delivered are never sent back", ctx do
      delivered = login("rt-delivered")
      home!(ctx.rt, "w2", delivered)
      pid = start!(ctx, "w2", delivered)

      # several polls go by
      for _ <- 1..4, do: _ = :sys.get_state(pid)
      Process.sleep(250)
      refute_received {:put, _, _, _, _}
    end

    test "an answered upload is not sent again; the next rotation is", ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "w3", delivered)
      start!(ctx, "w3", delivered)
      primary_answers(ctx.primary, [{200, "superseded"}])

      older = login("rt-older", "2026-12-04T09:00:00Z")
      rotate!(home, older)
      assert_receive {:put, _, _, ^older, _}, 2_000
      Process.sleep(250)
      refute_received {:put, _, _, _, _}

      newer = login("rt-newer", "2026-12-04T10:10:00Z")
      rotate!(home, newer)
      assert_receive {:put, _, _, ^newer, _}, 2_000
    end

    test "a refusal (422) is an answer too: the same bytes are not sent again", ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "w4", delivered)
      start!(ctx, "w4", delivered)
      primary_answers(ctx.primary, [{422, "invalid"}])

      rotate!(home, "not json")
      assert_receive {:put, _, _, "not json", _}, 2_000
      Process.sleep(250)
      refute_received {:put, _, _, _, _}
    end

    test "what was not answered is retried with a growing backoff, and only the newest bytes go",
         ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "w5", delivered)
      first = login("rt-first", "2026-12-04T10:01:00Z")
      newest = login("rt-newest", "2026-12-04T10:02:00Z")
      test = self()
      {:ok, seen} = Agent.start_link(fn -> 0 end)

      # no session yet (404), a staging failure (503), a proxy's 502, a 503, then the route.
      # The CLI rotates again while the second attempt is out.
      answers = {404, 503, 502, 503, 200}

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        n = Agent.get_and_update(seen, &{&1 + 1, &1 + 1})
        send(test, {:put, body, System.monotonic_time(:millisecond)})
        if n == 2, do: rotate!(home, newest)
        status = if n <= 5, do: elem(answers, n - 1), else: 200

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Jason.encode!(answer_body(status, "adopted")))
      end

      start!(ctx, "w5", delivered,
        config: %{ctx.config | req_options: [plug: plug]},
        backoff: [base: 80, max: 320, rand: fn _ -> 0 end]
      )

      rotate!(home, first)

      assert_receive {:put, ^first, t1}, 2_000
      assert_receive {:put, ^first, t2}, 2_000
      # from here on, only the newest bytes
      assert_receive {:put, ^newest, t3}, 2_000
      assert_receive {:put, ^newest, t4}, 2_000
      assert_receive {:put, ^newest, t5}, 2_000
      # answered (200): nothing more, though polls go on
      Process.sleep(400)
      refute_received {:put, _, _}

      # backoff: 60, 120, 240, 240 ms (3/4 of 80 doubling to 320; jitter pinned to 0)
      assert t2 - t1 >= 60
      assert t3 - t2 >= 120
      assert t4 - t3 >= 240
      assert t5 - t4 >= 240
    end

    test "a transport failure (the primary down) is retried the same way", ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "w6", delivered)
      test = self()

      {:ok, down?} = Agent.start_link(fn -> true end)

      plug = fn conn ->
        if Agent.get(down?, & &1) do
          send(test, :refused)
          Req.Test.transport_error(conn, :econnrefused)
        else
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:landed, body})

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"result":"adopted"}))
        end
      end

      start!(ctx, "w6", delivered, config: %{ctx.config | req_options: [plug: plug]})

      rotated = login(@marker, "2026-12-04T10:05:00Z")
      rotate!(home, rotated)
      assert_receive :refused, 2_000
      assert_receive :refused, 2_000

      Agent.update(down?, fn _ -> false end)
      assert_receive {:landed, ^rotated}, 2_000
    end

    test "pending bytes stay on the tmpfs: nothing on disk, in the watcher's state or in a log",
         ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "w7", delivered)
      primary_answers(ctx.primary, [], {503, nil})

      log =
        capture_log(fn ->
          pid = start!(ctx, "w7", delivered)
          rotate!(home, login(@marker, "2026-12-04T10:05:00Z"))
          assert_receive {:put, _, _, _, _}, 2_000
          assert_receive {:put, _, _, _, _}, 2_000

          # the watch keeps a digest of what it sent, never the bytes
          refute inspect(:sys.get_state(pid), limit: :infinity, printable_limit: :infinity) =~
                   @marker

          # the only copy is the live file on the tmpfs: nothing under the node's home
          # (disk) or anywhere else this test owns
          assert scan(ctx.rt) =~ @marker
          refute scan(ctx.disk) =~ @marker
          refute scan_outside(ctx.root, ctx.rt) =~ @marker
        end)

      refute log =~ @marker
    end

    test "only a regular file in a real directory is read: a link, a fifo or an oversize file is not sent",
         ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "w8", delivered)
      pid = start!(ctx, "w8", delivered)

      # a link to a file the node can read (the worker controls CODEX_HOME)
      elsewhere = Path.join(ctx.disk, "id_ed25519")
      File.write!(elsewhere, "PRIVATE KEY " <> @marker)
      File.rm!(Path.join(home, "auth.json"))
      File.ln_s!(elsewhere, Path.join(home, "auth.json"))
      _ = :sys.get_state(pid)
      Process.sleep(200)
      refute_received {:put, _, _, _, _}

      # a directory where the file was
      File.rm!(Path.join(home, "auth.json"))
      File.mkdir!(Path.join(home, "auth.json"))
      Process.sleep(200)
      refute_received {:put, _, _, _, _}

      # past the route's 64 KiB cap
      File.rmdir!(Path.join(home, "auth.json"))
      File.write!(Path.join(home, "auth.json"), String.duplicate("x", 64 * 1024 + 1))
      Process.sleep(200)
      refute_received {:put, _, _, _, _}

      # and a regular file again is sent
      rotated = login("rt-again", "2026-12-04T10:05:00Z")
      rotate!(home, rotated)
      assert_receive {:put, _, _, ^rotated, _}, 2_000
    end
  end

  describe "finish/2: the end of the run" do
    test "uploads the last rotation now, answers :done and ends", ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "f1", delivered)
      # an interval that never comes: only finish/2 can send it
      pid = start!(ctx, "f1", delivered, interval_ms: 60_000)

      last = login(@marker, "2026-12-04T10:05:00Z")
      rotate!(home, last)

      assert CredentialWatch.finish("f1", 5_000) == :done
      assert_received {:put, "/nodes/runs/f1/credentials/codex", _, ^last, _}
      assert gone?(pid)
      # nothing left to send: the login is gone from the tmpfs by the answer
      refute File.exists?(home)
    end

    test "with nothing new it sends nothing, answers :done and removes the home", ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "f2", delivered)
      start!(ctx, "f2", delivered, interval_ms: 60_000)

      assert CredentialWatch.finish("f2", 5_000) == :done
      refute_received {:put, _, _, _, _}
      refute File.exists?(home)
    end

    test "a finish that gets no answer in time leaves the home to the watch, which removes it when done",
         ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "f6", delivered)
      test = self()

      # a primary that holds the upload until the test lets it go
      plug = fn conn ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)
        send(test, {:held, self()})

        receive do
          :go -> :ok
        end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"result":"adopted"}))
      end

      pid =
        start!(ctx, "f6", delivered,
          interval_ms: 60_000,
          config: %{ctx.config | req_options: [plug: plug]}
        )

      rotate!(home, login(@marker, "2026-12-04T10:05:00Z"))

      assert CredentialWatch.finish("f6", 200) == :pending
      assert_receive {:held, ^pid}, 2_000
      assert File.exists?(Path.join(home, "auth.json"))

      send(pid, :go)
      assert gone?(pid)
      refute File.exists?(home)
    end

    test "with no watch for the run it answers :none", _ctx do
      assert CredentialWatch.finish("nobody", 1_000) == :none
    end

    test "when it cannot land: :pending; the watch keeps the home, retries, and removes it once answered",
         ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "f3", delivered)
      primary_answers(ctx.primary, [{503, nil}, {503, nil}, {503, nil}])
      pid = start!(ctx, "f3", delivered, interval_ms: 60_000)

      last = login(@marker, "2026-12-04T10:05:00Z")
      rotate!(home, last)

      assert CredentialWatch.finish("f3", 5_000) == :pending
      assert_received {:put, _, _, ^last, _}
      assert "f3" in CredentialWatch.run_ids()
      assert File.exists?(Path.join(home, "auth.json"))

      # two more 503s, then the route answers (200): the home goes, and so does the watch
      assert_receive {:put, _, _, ^last, _}, 2_000
      assert_receive {:put, _, _, ^last, _}, 2_000
      assert_receive {:put, _, _, ^last, _}, 2_000
      assert gone?(pid)
      refute File.exists?(home)
      refute File.exists?(Secrets.dir(ctx.rt, "f3"))
      refute "f3" in CredentialWatch.run_ids()
    end

    test "a pending upload gives up after give_up_ms and removes the home", ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "f4", delivered)
      primary_answers(ctx.primary, [], {503, nil})
      pid = start!(ctx, "f4", delivered, interval_ms: 60_000, give_up_ms: 300)

      rotate!(home, login(@marker, "2026-12-04T10:05:00Z"))

      log =
        capture_log(fn ->
          assert CredentialWatch.finish("f4", 5_000) == :pending
          assert gone?(pid)
        end)

      refute File.exists?(home)
      assert log =~ "f4"
      refute log =~ @marker
    end

    test "the owner's death ends the run: its last rotation is sent and the home removed", ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "f5", delivered)
      owner = spawn(fn -> Process.sleep(:infinity) end)
      pid = start!(ctx, "f5", delivered, owner: owner, interval_ms: 60_000)

      last = login(@marker, "2026-12-04T10:05:00Z")
      rotate!(home, last)
      Process.exit(owner, :kill)

      assert_receive {:put, _, _, ^last, _}, 2_000
      assert gone?(pid)
      refute File.exists?(home)
    end
  end

  describe "release/2: a new open of the same run" do
    test "a held home gets one last attempt, then goes, so the new open can write its own", ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "r1", delivered)
      primary_answers(ctx.primary, [], {503, nil})
      pid = start!(ctx, "r1", delivered, interval_ms: 60_000, backoff: [base: 60_000])

      last = login(@marker, "2026-12-04T10:05:00Z")
      rotate!(home, last)
      assert CredentialWatch.finish("r1", 5_000) == :pending
      assert_received {:put, _, _, ^last, _}

      primary_answers(ctx.primary, [], {200, "adopted"})
      assert :ok = CredentialWatch.release("r1", 5_000)
      assert_received {:put, _, _, ^last, _}
      # gone by the answer, so the new open can write its own at once
      refute File.exists?(home)
      assert gone?(pid)

      assert :ok = CredentialWatch.release("r1", 5_000)
    end

    # The new open watches the run under the same name; a registry frees a name only once
    # its holder is dead, so `:ok` means the old watch is gone, not just that it answered.
    test "it answers once the old watch is gone, so the new open can watch the run at once",
         ctx do
      delivered = login("rt-delivered")
      home!(ctx.rt, "r3", delivered)
      pid = start!(ctx, "r3", delivered, interval_ms: 60_000)
      ref = Process.monitor(pid)

      assert :ok = CredentialWatch.release("r3", 5_000)

      # no waiting here: it was gone before the answer
      assert_received {:DOWN, ^ref, :process, ^pid, :normal}
      home!(ctx.rt, "r3", delivered)
      new = start!(ctx, "r3", delivered, interval_ms: 60_000)
      assert new != pid
      assert CredentialWatch.run_ids() == ["r3"]
    end

    test "a watch that cannot answer in time is busy: the new open must not write over it",
         ctx do
      delivered = login("rt-delivered")
      home = home!(ctx.rt, "r2", delivered)
      test = self()

      plug = fn conn ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)
        send(test, {:held, self()})

        receive do
          :go -> :ok
        end

        Plug.Conn.send_resp(conn, 503, "{}")
      end

      pid = start!(ctx, "r2", delivered, config: %{ctx.config | req_options: [plug: plug]})
      rotate!(home, login(@marker, "2026-12-04T10:05:00Z"))
      # a poll's upload is out, and held
      assert_receive {:held, ^pid}, 2_000

      assert CredentialWatch.release("r2", 200) == {:error, :busy}

      # once it is answered, the release that was queued runs: the home goes
      send(pid, :go)
      assert_receive {:held, ^pid}, 2_000
      send(pid, :go)
      assert gone?(pid)
      refute File.exists?(home)
    end
  end
end
