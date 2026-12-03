defmodule Wardmast.NodeAgent.PodChannel.TransferMemoryTest do
  @moduledoc """
  bd-alr3zr (GitHub #1717): the controller moves the seed bundle (primary -> pod) and
  the checkpoint / final checkout (pod -> primary) and must never hold one whole: a
  checkout can be a gigabyte and the controller's limit is a few hundred MiB.

  Each test pushes `@total` bytes through the real `PodServer` (mTLS, Bandit) and
  `Upstream` to a stand-in primary that never keeps what it is sent, while a sampler
  records the VM's peak memory. The peak may grow by a small constant (a few chunks
  in flight at each hop), nowhere near `@total`. Set `TRANSFER_MEMORY_VERBOSE=1` to
  print the measured peaks.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Wardmast.NodeAgent.Config
  alias Wardmast.NodeAgent.PodChannel.{PodServer, Runs}
  alias Wardmast.NodeAgent.PodChannelKit, as: Kit

  @loopback {127, 0, 0, 1}
  @credential "arbn_test_credential"
  @chunk 262_144
  @chunks 1024
  @total @chunk * @chunks
  # 256 MiB moved; the VM's peak memory may grow by at most this much (a quarter). What is
  # measured is a constant: a few chunks buffered in the TLS connection processes of each hop.
  @allowed_growth 64 * 1024 * 1024

  defmodule Primary do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    @chunk 262_144
    @chunks 1024

    def init(opts), do: opts

    def call(%{method: "GET", path_info: ["nodes", "runs", _run, "seed.bundle"]} = conn, _opts) do
      block = :binary.copy("s", @chunk)
      conn = send_chunked(conn, 200)

      Enum.reduce(1..@chunks, conn, fn _, conn ->
        {:ok, conn} = chunk(conn, block)
        conn
      end)
    end

    def call(%{method: "PUT", path_info: ["nodes", "runs", _run, "checkout"]} = conn, _opts) do
      {size, conn} = drain(conn, 0)
      send_resp(conn, 200, ~s({"ingested":#{size}}))
    end

    def call(conn, _opts), do: send_resp(conn, 404, "")

    defp drain(conn, acc) do
      case read_body(conn, length: @chunk, read_length: @chunk) do
        {:ok, data, conn} -> {acc + byte_size(data), conn}
        {:more, data, conn} -> drain(conn, acc + byte_size(data))
      end
    end
  end

  setup do
    ca = Kit.ca()
    runs = start_supervised!({Runs, ca: ca, name: nil})

    primary =
      start_supervised!(
        {Bandit, plug: {Primary, []}, scheme: :http, ip: @loopback, port: 0},
        id: :primary
      )

    {:ok, {_, primary_port}} = ThousandIsland.listener_info(primary)

    config = %Config{
      primary_url: "http://127.0.0.1:#{primary_port}",
      credential: @credential,
      req_options: []
    }

    server =
      start_supervised!(
        {PodServer,
         identity: Kit.server_identity(ca),
         ca: ca,
         runs: runs,
         config: config,
         ip: @loopback,
         port: 0,
         notify: self(),
         max_upload_bytes: 2 * @total}
      )

    %{files: files} = Kit.boot!(runs, Kit.spec!("run-1"), @loopback)

    %{
      ca: ca,
      files: files,
      port: PodServer.port(server)
    }
  end

  # Peak of the VM's total memory while `fun` runs, over the memory just before it.
  defp peak_growth(label, fun) do
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    baseline = :erlang.memory(:total)
    me = self()
    sampler = spawn_link(fn -> sample(me, baseline) end)

    result = fun.()

    send(sampler, :stop)
    assert_receive {:peak, peak}, 5_000

    growth = peak - baseline

    if System.get_env("TRANSFER_MEMORY_VERBOSE") do
      IO.puts(
        "#{label}: moved #{div(@total, 1_048_576)} MiB, peak memory growth " <>
          "#{Float.round(growth / 1_048_576, 1)} MiB"
      )
    end

    {result, growth}
  end

  defp sample(parent, peak) do
    receive do
      :stop -> send(parent, {:peak, peak})
    after
      1 -> sample(parent, max(peak, :erlang.memory(:total)))
    end
  end

  defp transport(ctx), do: [transport_opts: Kit.client_opts(ctx.files, "control", ctx.ca)]

  test "the seed bundle is streamed to the pod, not held whole", ctx do
    {resp, growth} =
      peak_growth("seed.bundle", fn ->
        # The pod side discards what it reads too: only the count is kept.
        Req.get!(
          url: "https://localhost:#{ctx.port}/seed.bundle",
          connect_options: transport(ctx),
          retry: false,
          decode_body: false,
          receive_timeout: 60_000,
          into: fn {:data, data}, {req, resp} ->
            n = Req.Response.get_private(resp, :n, 0) + byte_size(data)
            {:cont, {req, Req.Response.put_private(resp, :n, n)}}
          end
        )
      end)

    assert resp.status == 200
    assert Req.Response.get_private(resp, :n) == @total
    assert growth < @allowed_growth
  end

  test "an upload (checkpoint / final checkout) is forwarded chunk by chunk", ctx do
    block = :binary.copy("c", @chunk)
    body = Stream.map(1..@chunks, fn _ -> block end)

    {resp, growth} =
      peak_growth("checkpoint", fn ->
        Req.put!(
          url: "https://localhost:#{ctx.port}/checkpoint",
          connect_options: transport(ctx),
          retry: false,
          decode_body: false,
          receive_timeout: 60_000,
          headers: [
            {"content-type", "application/x-git-bundle"},
            {"content-length", Integer.to_string(@total)}
          ],
          body: body
        )
      end)

    assert resp.status == 200
    assert Jason.decode!(resp.body) == %{"ingested" => @total}
    assert growth < @allowed_growth
  end
end
