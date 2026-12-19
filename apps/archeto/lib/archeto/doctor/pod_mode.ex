defmodule Archeto.Doctor.PodMode do
  @moduledoc """
  `arb doctor`: the pod-mode checks (K8S-14, bd-7n30mb), served at
  `GET /api/server/pod_mode`. Empty outside pod mode (`Archeto.PodMode`), so a host
  install's doctor is unchanged.

  Rows (`id`):

    * `screenshots` — can this pod run the screenshot capture sandbox (bubblewrap in
      user namespaces)? A pod with the default seccomp profile or without user
      namespaces cannot; capture is then **refused** (skipped with "capture needs a
      sandbox: ..."), never run unsandboxed (`Archeto.Screenshots.Capture.Sandbox`).
    * `pty_sessions` — coordinator PTY sessions need a local terminal host and are
      unsupported in a pod: always a warning.
    * `install_id` — the install id the node containers are labelled with comes from
      config (`WARDMAST_INSTALL_ID` / `_FILE`), not the data volume.
    * `readyz` — the readiness probe answers (`GET /readyz` on this pod's own port).
    * `volumes` — the data and cache paths accept a write (a probe file, removed again).
    * `object_store` — the configured bucket answers a HEAD (`Archeto.ObjectStore.head/2` on
      a key that does not exist: not found is reachable, anything else is not). The
      put/head/delete probe is the separate `object_store` row of the main doctor.
    * `leader_lease` — this pod holds the K8S-13 lease (`Archeto.Leader`). Where no lease is
      in use (SQLite: the ReadWriteOnce volume is the fence) it says so and is ok.
    * `images` — where a node's images come from (bd-yprynn, bd-iy285l): the release's
      controller (also the canary) and worker base by digest, and the run image the server
      composes from that base and pushes to `nodes.registry`. Without `nodes.registry` a
      cluster run holds (`{:pod_mode_no_builder, %{needs: :registry}}`) and the row fails.

  A row is `%{id, status: "ok" | "warn" | "fail", detail, hint}`.
  """

  alias Archeto.Config.Paths
  alias Archeto.{Leader, ObjectStore, PodMode, Settings}
  alias Archeto.Screenshots.Capture.Sandbox.Bwrap
  alias Archeto.Worker.Image.Publisher

  @type row :: %{
          required(:id) => String.t(),
          required(:status) => String.t(),
          required(:detail) => String.t(),
          required(:hint) => String.t() | nil
        }

  @doc """
  The report. Test seams, each defaulting to the real probe: `:capture_status` (0-arity,
  `:ok | {:error, reason}`; the cached `Bwrap.status/0`), `:readyz` (0-arity, `:ok | {:error,
  reason}`), `:paths` (`[{label, path}]` to write-probe: the data home and the cache root),
  `:object_store` (0-arity, `:ok | {:error, reason}`) and `:leader` (0-arity, `{:held, token} |
  :no_lease | {:error, :not_leader}`).
  """
  @spec report(keyword()) :: %{enabled: boolean(), checks: [row()]}
  def report(opts \\ []) do
    if PodMode.enabled?() do
      %{
        enabled: true,
        checks: [
          screenshots(opts),
          pty_sessions(),
          install_id(),
          readyz(opts),
          volumes(opts),
          object_store(opts),
          leader_lease(opts),
          images(opts)
        ]
      }
    else
      %{enabled: false, checks: []}
    end
  end

  defp screenshots(opts) do
    case capture_status(opts) do
      :ok ->
        row("screenshots", "ok", "screenshot capture works: bubblewrap runs in a user namespace")

      {:error, reason} ->
        row(
          "screenshots",
          "warn",
          "screenshot capture is refused in this pod: #{reason}",
          "Screenshot capture runs the app in bubblewrap, which needs unprivileged user " <>
            "namespaces: run the pod with a seccomp profile that allows them (not the default " <>
            "RuntimeDefault on a hardened node) and install bubblewrap in the image. " <>
            "Without it, capture is skipped, never run unsandboxed."
        )
    end
  end

  defp capture_status(opts) do
    fun = Keyword.get(opts, :capture_status, &Bwrap.status/0)

    case fun.() do
      :ok -> :ok
      {:error, reason} -> {:error, describe(reason)}
      other -> {:error, inspect(other)}
    end
  rescue
    e -> {:error, "the capture probe raised: " <> Exception.message(e)}
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: Bwrap.describe(reason)

  defp pty_sessions do
    row(
      "pty_sessions",
      "warn",
      "coordinator PTY sessions are unsupported in pod mode (they need a local terminal host)",
      "Run coordinator sessions on a workstation against this server; workers run on nodes."
    )
  end

  defp install_id do
    case PodMode.install_id() do
      {:ok, _} ->
        row("install_id", "ok", "the install id comes from config (WARDMAST_INSTALL_ID)")

      :none ->
        row(
          "install_id",
          "warn",
          "the install id is read from the data volume: a replacement pod on a fresh volume " <>
            "mints a new one and orphans the node containers labelled with the old id",
          "Set WARDMAST_INSTALL_ID (or WARDMAST_INSTALL_ID_FILE to a mounted Secret) in the chart."
        )

      {:error, message} ->
        row("install_id", "fail", message, "Fix WARDMAST_INSTALL_ID or WARDMAST_INSTALL_ID_FILE.")
    end
  end

  # ---- K8S-7 (bd-d7mksj): the pod's own health -----------------------------------------

  defp readyz(opts) do
    case guarded(Keyword.get(opts, :readyz, &probe_readyz/0)) do
      :ok ->
        row("readyz", "ok", "GET /readyz answers 200 on this pod")

      {:error, reason} ->
        row(
          "readyz",
          "fail",
          "GET /readyz does not answer: #{reason}",
          "The readiness probe takes the pod out of the Service. Read the pod's log and " <>
            "`kubectl describe pod`; a 503 names what is not ready (database, repos, lease)."
        )
    end
  end

  defp probe_readyz do
    url = "http://127.0.0.1:#{Archeto.Env.server_port()}/readyz"

    case Req.get(url, retry: false, receive_timeout: 3_000, connect_options: [timeout: 3_000]) do
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status, body: body}} -> {:error, "HTTP #{status} #{brief(body)}"}
      {:error, reason} -> {:error, "cannot connect (#{inspect(reason)})"}
    end
  end

  defp brief(%{"reason" => reason}), do: to_string(reason)
  defp brief(body) when is_binary(body), do: String.slice(body, 0, 80)
  defp brief(_), do: ""

  defp volumes(opts) do
    paths = Keyword.get_lazy(opts, :paths, &default_paths/0)

    case Enum.find_value(paths, &unwritable/1) do
      nil ->
        row(
          "volumes",
          "ok",
          "writable: " <> Enum.map_join(paths, ", ", fn {label, path} -> "#{label} #{path}" end)
        )

      {label, path, reason} ->
        row(
          "volumes",
          "fail",
          "the #{label} path #{path} is not writable (#{reason})",
          "Check the volume mounted there (storage.* in the chart): it must exist, be writable " <>
            "by the pod's user (fsGroup) and not be a read-only mount."
        )
    end
  end

  defp default_paths do
    [{"data", Archeto.Env.data_home()}, {"cache", Paths.cache_root() || Paths.repos_root()}]
  end

  defp unwritable({label, path}) do
    probe = Path.join(path, ".doctor-write-probe-#{System.unique_integer([:positive])}")

    result =
      with :ok <- File.write(probe, "ok") do
        File.rm(probe)
      end

    case result do
      :ok -> nil
      {:error, reason} -> {label, path, :file.format_error(reason)}
    end
  end

  defp object_store(opts) do
    case guarded(Keyword.get(opts, :object_store, &probe_object_store/0)) do
      :ok ->
        row("object_store", "ok", "the configured bucket answers a HEAD")

      {:error, reason} ->
        row(
          "object_store",
          "fail",
          "object storage is not reachable: #{reason}",
          "Check the chart's objectStore.* values (endpoint, bucket, region, credentials) " <>
            "and that the pod can reach the endpoint (NetworkPolicy, DNS, proxy)."
        )
    end
  end

  # A HEAD of a key nothing writes: "not found" proves the bucket was reached and the
  # credentials accepted; anything else (403, a transport error, a missing bucket) did not.
  defp probe_object_store do
    case ObjectStore.head(".doctor-reachability-probe") do
      {:ok, _meta} -> :ok
      {:error, :not_found} -> :ok
      {:error, {:invalid_config, message}} -> {:error, message}
      {:error, reason} -> {:error, describe_store(reason)}
    end
  end

  defp describe_store({:http, status, ""}), do: "HTTP #{status}"
  defp describe_store({:http, status, code}), do: "HTTP #{status} #{code}"
  defp describe_store({:transport, reason}), do: "cannot reach the endpoint (#{inspect(reason)})"
  defp describe_store({:credentials, reason}), do: "no credentials (#{inspect(reason)})"
  defp describe_store({:io, posix}), do: "filesystem error (#{inspect(posix)})"
  defp describe_store(other), do: inspect(other)

  defp leader_lease(opts) do
    case opts |> Keyword.get(:leader, &leader_state/0) |> guarded_leader() do
      {:held, token} ->
        row("leader_lease", "ok", "this pod holds the leader lease (fencing token #{token})")

      :no_lease ->
        row(
          "leader_lease",
          "ok",
          "no lease in use: on SQLite the ReadWriteOnce volume is the single-writer fence"
        )

      {:error, :not_leader} ->
        row(
          "leader_lease",
          "fail",
          "this pod does not hold the leader lease: another instance is the writer, or the " <>
            "lease expired",
          "The chart runs one replica. Look for a second pod (`kubectl get pods`) or a stale " <>
            "one still terminating; this pod takes the lease once the other's expires."
        )
    end
  end

  # `Leader.readiness/0` is `:ok` both when the lease is held and when no leader runs, so the
  # fencing token tells them apart.
  defp leader_state do
    case Leader.readiness() do
      :ok ->
        case Leader.fencing_token() do
          nil -> :no_lease
          token -> {:held, token}
        end

      {:error, :not_leader} ->
        {:error, :not_leader}
    end
  end

  defp guarded_leader(fun) do
    fun.()
  rescue
    _ -> {:error, :not_leader}
  end

  defp guarded(fun) do
    case fun.() do
      :ok -> :ok
      {:error, reason} -> {:error, if(is_binary(reason), do: reason, else: inspect(reason))}
      other -> {:error, inspect(other)}
    end
  rescue
    e -> {:error, "the probe raised: " <> Exception.message(e)}
  end

  # ---- bd-yprynn: where a node's images come from ---------------------------------------

  # Pod mode cannot build (no podman, skopeo or buildah in the server image), so a node is
  # handed the release's own controller (also the canary) and worker base images by
  # digest (`Archeto.Worker.Image.PodImages`), and a run image the server composed from
  # that base plus the provider CLIs and pushed to nodes.registry (bd-iy285l,
  # `Archeto.Worker.Image.Composer`). This reports what the publisher resolved, composed
  # and, when something is missing, why: its snapshot, never a registry call from the
  # doctor.
  defp images(opts) do
    facts = Keyword.get(opts, :images, &image_facts/0).()
    published = Map.new(facts.published, &{&1.kind, &1.ref})
    errors = Map.get(facts, :errors, %{})

    parts = [
      "controller (and canary): " <> image_line(published[:controller], errors[:controller]),
      "worker base: " <> image_line(published[:worker_base], errors[:worker_base]),
      "run image: " <> run_line(facts.registry, published[:worker], errors[:worker])
    ]

    release? = Map.has_key?(published, :controller) and Map.has_key?(published, :worker_base)

    cond do
      facts.registry in [nil, ""] ->
        row(
          "images",
          "fail",
          "nodes.registry is not set: " <> Enum.join(parts, "; "),
          "Set nodes.registry (`arb settings set nodes.registry <host/path>`, a private " <>
            "registry): a node pulls under that prefix, the server pushes the run images it " <>
            "composes there, and the release images need their own prefix in the node's " <>
            "`registries` (docs/kubernetes-pod-mode-images.md)."
        )

      release? and is_nil(errors[:worker]) ->
        row(
          "images",
          "ok",
          Enum.join(parts, "; ") <>
            ". A repo's own Containerfile or prebuilt image is not built in pod mode."
        )

      release? ->
        row(
          "images",
          "fail",
          Enum.join(parts, "; "),
          "The run image is the release worker base plus one layer with the provider CLIs, " <>
            "composed by the server and pushed to nodes.registry. A failure is the base (read " <>
            "from the release registry by digest), the CLI cache (pinned and hash-checked) or " <>
            "nodes.registry (its login, its reachability from the pod, or an anonymous read " <>
            "it allows without `nodes.registry_public_ok`); see docs/kubernetes-pod-mode-images.md."
        )

      true ->
        reason =
          if errors == %{} and facts.last_error,
            do: " (last error: #{facts.last_error})",
            else: ""

        row(
          "images",
          "fail",
          Enum.join(parts, "; ") <> reason,
          "A pod-mode server names the images its own release published to GHCR " <>
            "(archeto-controller, archeto-worker-base, tagged with the server version). A " <>
            "missing image means the version is not a released one, or GHCR is unreachable " <>
            "from the pod (NetworkPolicy, proxy, DNS): run a released server version, or " <>
            "mirror both images and set the repositories (docs/kubernetes-pod-mode-images.md)."
        )
    end
  end

  defp image_line(nil, nil), do: "missing"
  defp image_line(nil, error), do: "missing (#{error})"
  defp image_line(ref, _error), do: ref

  defp run_line(registry, _ref, _error) when registry in [nil, ""],
    do:
      "not composed, it has no registry to go to, so a cluster run holds " <>
        "({:pod_mode_no_builder, %{needs: :registry}})"

  defp run_line(_registry, _ref, error) when is_binary(error),
    do: "the last compose failed (#{error})"

  defp run_line(_registry, ref, nil) when is_binary(ref), do: "last composed " <> ref

  defp run_line(registry, nil, nil),
    do:
      "composed (the worker base plus the provider CLI layer) for the first cluster run " <>
        "and pushed to #{registry}"

  defp image_facts do
    %{
      registry: Settings.nodes_registry(),
      published: Publisher.published(),
      last_error: Publisher.last_error(),
      errors: Publisher.errors()
    }
  end

  defp row(id, status, detail, hint \\ nil),
    do: %{id: id, status: status, detail: detail, hint: hint}
end
