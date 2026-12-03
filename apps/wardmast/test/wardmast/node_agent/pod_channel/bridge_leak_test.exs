defmodule Wardmast.NodeAgent.PodChannel.BridgeLeakTest do
  @moduledoc """
  bd-alr3zr (GitHub #1717): the k8s node controller was OOM-killed at 512Mi while it
  logged one `pod channel: bridge connection ... tlsv1.3` line every ~4 s, so memory
  that grows with every bridge connection was the first suspect.

  These tests open and close a few hundred real mTLS bridge connections through the
  real `BridgeListener` and `Wardmast.NodeAgent.Bridge`, by every way one can end
  (the pod closes after sending, closes without sending, the primary resets the
  stream, the handshake is refused, the client never speaks TLS, the channel is down
  and the connection is held), and assert that nothing survives: no stream, no
  connection process, no monitor, no queued message, and the heaps of the bridge, the
  primary's end, the listener and the run registry, plus VM binary / ETS memory, back
  within a small margin of where they started. The measured numbers are
  printed by `BRIDGE_LEAK_VERBOSE=1 mix test`.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log
  @moduletag :tmp_dir

  alias Wardmast.NodeAgent.Bridge
  alias Wardmast.NodeAgent.PodChannel.{BridgeListener, Runs}
  alias Wardmast.NodeAgent.PodChannelKit, as: Kit
  alias Wardmast.Nodes.Bridge.Frame

  @loopback {127, 0, 0, 1}
  @cycles 40

  defmodule FakePrimary do
    @moduledoc false
    # The primary's end of the channel: returns the credit and the link's `recv` for every
    # frame and answers a close with a close, like `Wardmast.Nodes.Bridge` does.
    use GenServer

    def start_link(bridge), do: GenServer.start_link(__MODULE__, bridge)
    @impl true
    def init(bridge), do: {:ok, bridge}

    @impl true
    def handle_call({:push, _topic, "bridge.data", {:binary, frame}}, _from, bridge) do
      {:ok, %{stream: id, bytes: bytes}} = Frame.decode(frame)
      n = byte_size(bytes)
      Wardmast.NodeAgent.Bridge.from_primary(bridge, "bridge.recv", %{"n" => n})
      Wardmast.NodeAgent.Bridge.from_primary(bridge, "bridge.credit", %{"stream" => id, "n" => n})
      {:reply, "ref", bridge}
    end

    def handle_call({:push, _topic, "bridge.close", %{"stream" => id}}, _from, bridge) do
      Wardmast.NodeAgent.Bridge.from_primary(bridge, "bridge.close", %{"stream" => id})
      {:reply, "ref", bridge}
    end

    def handle_call({:push, _topic, _event, _payload}, _from, bridge), do: {:reply, "ref", bridge}
  end

  setup %{tmp_dir: tmp} do
    ca = Kit.ca()
    runs = start_supervised!({Runs, ca: ca, name: nil})
    bridge = start_supervised!({Bridge, node_home: tmp, name: nil, hold_ms: 60_000})
    {:ok, primary} = FakePrimary.start_link(bridge)
    :ok = Bridge.attach(bridge, primary, "node:n1")

    listener =
      start_supervised!(
        {BridgeListener,
         identity: Kit.server_identity(ca),
         ca: ca,
         runs: runs,
         bridge: bridge,
         ip: @loopback,
         port: 0,
         notify: self(),
         handshake_timeout_ms: 300}
      )

    %{files: files} = Kit.boot!(runs, Kit.spec!("run-1", ["proxy"]), @loopback)

    %{
      ca: ca,
      bridge: bridge,
      primary: primary,
      owners: [bridge, primary, listener, runs],
      port: BridgeListener.port(listener),
      client_opts: [:binary, active: false] ++ Kit.client_opts(files, "proxy", ca)
    }
  end

  # ---- measuring ---------------------------------------------------------------------

  # `owners` are the processes that would hold leaked per-connection state (the bridge, the
  # primary's end, the listener, the run registry). Their own heaps are measured, not the
  # VM-wide `:processes` total, which also moves with ssl's and other tests' processes.
  defp snapshot(owners) do
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    mem = :erlang.memory()

    %{
      procs: length(Process.list()),
      processes: owners |> Enum.map(&owner_memory/1) |> Enum.sum(),
      binary: mem[:binary],
      ets: mem[:ets]
    }
  end

  defp owner_memory(pid) do
    case Process.info(pid, :memory) do
      {:memory, bytes} -> bytes
      nil -> 0
    end
  end

  defp report(label, before_, after_) do
    if System.get_env("BRIDGE_LEAK_VERBOSE") do
      IO.puts(
        "#{label}: procs #{before_.procs} -> #{after_.procs}, " <>
          "owners #{kib(before_.processes)} -> #{kib(after_.processes)} KiB, " <>
          "binary #{kib(before_.binary)} -> #{kib(after_.binary)} KiB, " <>
          "ets #{kib(before_.ets)} -> #{kib(after_.ets)} KiB"
      )
    end
  end

  defp kib(bytes), do: div(bytes, 1024)

  # Wait (bounded) for `fun` to be true; the cleanup after a close is asynchronous.
  defp eventually(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition never became true")

      true ->
        receive do
        after
          25 -> eventually(fun, tries - 1)
        end
    end
  end

  defp await_verdicts(0), do: :ok

  defp await_verdicts(n) do
    assert_receive {:pod_channel_verdict, :bridge, _}, 5_000
    await_verdicts(n - 1)
  end

  defp drain do
    receive do
      _ -> drain()
    after
      0 -> :ok
    end
  end

  # Nothing of the connections may remain: no stream, nothing held, no queued message and
  # no monitor on the bridge, and the VM's processes and memory back where they began.
  defp assert_clean(ctx, baseline, label) do
    eventually(fn -> Bridge.info(ctx.bridge) == %{streams: [], held: 0, inflight: 0} end)
    eventually(fn -> length(Process.list()) <= baseline.procs end)

    after_ = snapshot(ctx.owners)
    report(label, baseline, after_)

    assert Bridge.info(ctx.bridge) == %{streams: [], held: 0, inflight: 0}
    assert Process.info(ctx.bridge, :message_queue_len) == {:message_queue_len, 0}
    # the one monitor a bridge keeps is the attached channel's
    assert {:monitors, [_channel]} = Process.info(ctx.bridge, :monitors)
    assert after_.procs <= baseline.procs
    # 160+ connections of ~20 KiB each went through: a leak of even a kilobyte per
    # connection would be over this.
    assert after_.binary - baseline.binary < 512 * 1024
    assert after_.processes - baseline.processes < 256 * 1024
    assert after_.ets - baseline.ets < 256 * 1024
  end

  # ---- the ways a bridge connection ends ---------------------------------------------

  test "the pod sends, then closes", ctx do
    warm(ctx)
    baseline = snapshot(ctx.owners)

    for _ <- 1..@cycles do
      {:ok, sock} = :ssl.connect(@loopback, ctx.port, ctx.client_opts, 5_000)
      :ok = :ssl.send(sock, :binary.copy("x", 20_000))
      :ssl.close(sock)
    end

    await_verdicts(@cycles)
    assert_clean(ctx, baseline, "send then close")
  end

  test "the pod closes without sending a byte", ctx do
    warm(ctx)
    baseline = snapshot(ctx.owners)

    for _ <- 1..@cycles do
      {:ok, sock} = :ssl.connect(@loopback, ctx.port, ctx.client_opts, 5_000)
      :ssl.close(sock)
    end

    await_verdicts(@cycles)
    assert_clean(ctx, baseline, "close without sending")
  end

  test "the primary resets the stream while the pod is connected", ctx do
    warm(ctx)
    baseline = snapshot(ctx.owners)

    socks =
      for _ <- 1..@cycles do
        {:ok, sock} = :ssl.connect(@loopback, ctx.port, ctx.client_opts, 5_000)
        :ok = :ssl.send(sock, "hello")
        sock
      end

    await_verdicts(@cycles)
    eventually(fn -> length(Bridge.info(ctx.bridge).streams) == @cycles end)

    for id <- Bridge.info(ctx.bridge).streams,
        do: Bridge.from_primary(ctx.bridge, "bridge.reset", %{"stream" => id})

    eventually(fn -> Bridge.info(ctx.bridge).streams == [] end)
    Enum.each(socks, &:ssl.close/1)
    assert_clean(ctx, baseline, "primary reset")
  end

  test "a refused handshake and a client that never speaks TLS", ctx do
    warm(ctx)
    baseline = snapshot(ctx.owners)

    for _ <- 1..@cycles do
      # no client certificate: refused after the handshake
      case :ssl.connect(
             @loopback,
             ctx.port,
             [:binary, active: false] ++ Kit.client_opts_no_cert(ctx.ca),
             5_000
           ) do
        {:ok, sock} -> :ssl.close(sock)
        {:error, _} -> :ok
      end

      # a TCP connection that sends nothing until the handshake timeout drops it
      {:ok, raw} = :gen_tcp.connect(@loopback, ctx.port, [:binary, active: false])
      :gen_tcp.close(raw)
    end

    await_verdicts(2 * @cycles)
    assert_clean(ctx, baseline, "refused / silent")
  end

  test "connections held while the channel is down are dropped, not kept", ctx do
    warm(ctx)
    :ok = Bridge.detach(ctx.bridge)
    baseline = snapshot(ctx.owners)

    socks =
      for _ <- 1..(@cycles + 10) do
        {:ok, sock} = :ssl.connect(@loopback, ctx.port, ctx.client_opts, 5_000)
        sock
      end

    await_verdicts(@cycles + 10)
    # the hold is capped (`:hold_max`, default 32): the overflow is closed at once
    assert Bridge.info(ctx.bridge).held <= 32

    # the run ends: what was held goes with it
    :ok = Bridge.release(ctx.bridge, "run-1")
    :ok = Bridge.attach(ctx.bridge, ctx.primary, "node:n1")
    Enum.each(socks, &:ssl.close/1)
    drain()
    assert_clean(ctx, baseline, "held while detached")
  end

  # The first connection pays one-off costs (the ssl application's own tables, loaded
  # modules, the certificate cache): take them before the baseline.
  defp warm(ctx) do
    {:ok, sock} = :ssl.connect(@loopback, ctx.port, ctx.client_opts, 5_000)
    :ok = :ssl.send(sock, "warm")
    :ssl.close(sock)
    await_verdicts(1)
    eventually(fn -> Bridge.info(ctx.bridge).streams == [] end)
  end
end
