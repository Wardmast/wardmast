defmodule Wardmast.NodeAgent.PodRuntimeHarness do
  @moduledoc false
  # The pod's shell scripts (`priv/k8s_pod/seed`, `snapshotter`, the entry
  # wrapper) against the controller's real `:9444` listener
  # (`Wardmast.NodeAgent.PodChannel.PodServer`) and a stand-in primary that serves
  # a real git bundle and records what the controller forwards. Used by the
  # local-`sh` harness and the opt-in podman one.

  import ExUnit.Callbacks, only: [start_supervised!: 2]

  alias Wardmast.NodeAgent.Config
  alias Wardmast.NodeAgent.PodChannel.{Cert, PodServer, Runs}
  alias Wardmast.NodeAgent.PodChannelKit, as: Kit

  @loopback {127, 0, 0, 1}
  @credential "arbn_harness_credential"
  @run "run-1"

  def run_id, do: @run

  @doc """
  The spec overrides of a resumed run: the `config_dir` mount `ContainerSpawn.remote_spec/3`
  builds, naming the session transcript at `path` (relative to the config dir) by size and
  digest, for the seed to fetch through the controller.
  """
  def session_spec(path, bytes, sha256) do
    %{
      "mounts" => [
        %{"kind" => "worktree", "path" => "/work/tree"},
        %{
          "kind" => "config_dir",
          "path" => "/cfg",
          "files" => %{"settings.json" => Base.encode64("{}")},
          "session" => %{"path" => path, "bytes" => bytes, "sha256" => sha256}
        }
      ]
    }
  end

  defmodule Primary do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(%{method: "GET", path_info: ["nodes", "runs", run, "seed.bundle"]} = conn, opts) do
      send(Keyword.fetch!(opts, :test), {:primary, :seed, run})
      conn |> send_file(200, Keyword.fetch!(opts, :bundle))
    end

    def call(%{method: "GET", path_info: ["nodes", "runs", run, "session"]} = conn, opts) do
      send(Keyword.fetch!(opts, :test), {:primary, :session, run})

      case Keyword.get(opts, :session) do
        nil -> send_resp(conn, 404, ~s({"error":"This run resumes no session"}))
        path -> conn |> put_resp_content_type("application/x-ndjson") |> send_file(200, path)
      end
    end

    def call(%{method: "PUT", path_info: ["nodes", "runs", run, kind]} = conn, opts) do
      {:ok, body, conn} = read_all(conn, "")
      send(Keyword.fetch!(opts, :test), {:primary, kind, run, body})
      send_resp(conn, 200, ~s({"ingested":#{byte_size(body)}}))
    end

    # SI10: a run's login, carried back by the snapshotter through the controller's relay
    # (`NodeCredentialController`'s route); recorded as `"credentials/<provider>"`.
    def call(
          %{method: "PUT", path_info: ["nodes", "runs", run, "credentials", provider]} = conn,
          opts
        ) do
      {:ok, body, conn} = read_all(conn, "")
      send(Keyword.fetch!(opts, :test), {:primary, "credentials/" <> provider, run, body})
      send_resp(conn, 200, ~s({"result":"adopted"}))
    end

    def call(conn, _opts), do: send_resp(conn, 404, "")

    defp read_all(conn, acc) do
      case read_body(conn) do
        {:ok, data, conn} -> {:ok, acc <> data, conn}
        {:more, data, conn} -> read_all(conn, acc <> data)
      end
    end
  end

  @doc "Run `git` in `dir` with a fixed identity; the output."
  def git!(dir, args, env \\ []) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false"] ++
          args,
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"} | env]
      )

    out
  end

  @doc """
  A fixture repo with `main` (one commit) and `feature/x` (one more) and the
  seed bundle the primary would serve for it. `%{repo, bundle, head, base}`.
  """
  def fixture!(dir) do
    repo = Path.join(dir, "fixture")
    File.mkdir_p!(Path.join(repo, "lib"))
    git!(repo, ["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "README.md"), "hello\n")
    File.write!(Path.join(repo, "lib/a.ex"), "defmodule A do\nend\n")
    File.write!(Path.join(repo, "run.sh"), "#!/bin/sh\n")
    File.chmod!(Path.join(repo, "run.sh"), 0o755)
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "-m", "base"])
    git!(repo, ["checkout", "-q", "-b", "feature/x"])
    File.write!(Path.join(repo, "lib/b.ex"), "defmodule B do\nend\n")
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "-m", "feature"])

    bundle = Path.join(dir, "seed.bundle")
    git!(repo, ["bundle", "create", bundle, "refs/heads/feature/x", "refs/heads/main"])

    %{
      repo: repo,
      bundle: bundle,
      head: String.trim(git!(repo, ["rev-parse", "refs/heads/feature/x"])),
      base: String.trim(git!(repo, ["rev-parse", "refs/heads/main"]))
    }
  end

  @doc """
  Start the controller side: CA, run table, stand-in primary, the `:9444`
  listener. Returns the paths and ports the scripts need, plus `nonce` for a
  freshly registered run with `spec_overrides`.
  """
  def start!(dir, fixture, spec_overrides \\ %{}) do
    ca = Kit.ca()
    runs = start_supervised!({Runs, ca: ca, name: nil}, id: :harness_runs)

    primary =
      start_supervised!(
        {Bandit,
         plug:
           {Primary, test: self(), bundle: fixture.bundle, session: Map.get(fixture, :session)},
         scheme: :http,
         ip: @loopback,
         port: 0},
        id: :harness_primary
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
         max_upload_bytes: 50_000_000},
        id: :harness_server
      )

    ca_file = Path.join(dir, "ca.crt")
    File.write!(ca_file, Cert.pem_cert(ca.der))

    spec = Kit.spec!(@run, ["proxy", "arb"], spec_overrides)
    {:ok, nonce} = Runs.register(runs, spec, DateTime.add(DateTime.utc_now(), 600))
    :ok = Runs.bind_pod_ip(runs, @run, @loopback)

    %{
      runs: runs,
      ca_file: ca_file,
      port: PodServer.port(server),
      nonce: nonce
    }
  end

  @doc """
  The shell the scripts run under: `dash` when the host has it, as the image's
  `/bin/sh` is (Debian), else `sh`. A bashism fails here rather than in a pod.
  """
  def shell, do: System.find_executable("dash") || System.find_executable("sh")

  @doc """
  Unsets every `ARB_*` variable this BEAM inherited (bd-1wb8k1). On a cluster pod the test
  run is a child of the real worker, whose entry wrapper exported the pod's own `ARB_*`
  (`ARB_EVENTS`, `ARB_EVENTS_DIR`, `ARB_RUN_DIR`, ...). A pod script spawned by a test with
  only the keys the test lists would otherwise read the rest from the real pod and act on
  its files. Put this first in the `env:` list, the test's own keys after it.
  """
  def scrub_pod_env do
    for {"ARB_" <> _ = k, _} <- System.get_env(), do: {k, nil}
  end

  @doc "An `env:` list for `Port.open/2`: `nil` values unset the variable."
  def port_env(env) do
    for {k, v} <- env, do: {String.to_charlist(k), if(v, do: String.to_charlist(v), else: false)}
  end

  @doc "The path of a script under `priv/k8s_pod`."
  def script(name), do: Path.join(Application.app_dir(:wardmast, "priv/k8s_pod"), name)
end
