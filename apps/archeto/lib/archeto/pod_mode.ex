defmodule Archeto.PodMode do
  @moduledoc """
  The pod-mode profile (K8S-14, bd-7n30mb; design bd-1ox9yn §2 rows 17-25, §7): one
  switch, `WARDMAST_POD_MODE=1` (set by the server chart), that turns the server into
  a Kubernetes pod's process. Without it nothing here changes behaviour.

  ## What it switches

  | Subsystem | In pod mode |
  | --- | --- |
  | `arb server deploy`, `arb self-update`, the dashboard's Update button, `POST /api/release/deploy` | refused, with the exact `helm upgrade` for the version (`update_instructions/1`, `helm_command/1`; K8S-7): the image is the release |
  | `Archeto.Nodes.InstallId` | `WARDMAST_INSTALL_ID` or the file `WARDMAST_INSTALL_ID_FILE` (a mounted Secret) wins over `<data home>/install-id`, so a new pod keeps the id its node containers are labelled with and reaps instead of orphaning them |
  | `nodes.local_max_workers` | defaults to `0` (an explicit operator override still wins, except `--over-cap`, which never goes over a pod-mode 0) |
  | `worker.placement` | a workspace that does not set it is `remote_only` |
  | runs that are not placement-eligible | **held, not run on the pod**: see "Held kinds" |
  | memory root | mirrored from the ObjectStore at boot, written through on change (`Archeto.PodMode.MemoryMirror`) |
  | server log | stdout only: no file log (`log_to_file?/0`) |
  | node-checkout scratch | swept at boot (`Archeto.PodMode.Boot`) |
  | worker images | no builder in the server image (no podman, skopeo, buildah): the release's controller (also the canary) and worker base images are named by digest (`Archeto.Worker.Image.PodImages`, bd-yprynn); a run image is composed without one, the worker base by digest plus one layer of pinned provider CLIs, and pushed to the private `nodes.registry` (`Archeto.Worker.Image.Composer`, bd-iy285l); with no `nodes.registry`, or for a repo's own image, a run is `{:pod_mode_no_builder, _}`, held (`docs/kubernetes-pod-mode-images.md`) |
  | `arb doctor` | `pod mode` rows: node images (which release images resolved, by digest, the last composed run image, and what is missing), screenshot capture feasibility (bwrap, user namespaces), coordinator PTY sessions unsupported, the install id, `/readyz`, the data and cache volumes, object storage and the leader lease (K8S-7); the host-only checks (data home / unit pin, worker-memory unit, last deploy, primary checkout) are omitted |

  ## Held kinds

  Only a podman-backed Claude run with a private clone may go to a node
  (`Archeto.Nodes.Placement.eligible/1`). With the pod's own cap at 0, every other
  run is held by `Archeto.Nodes.LocalCapacity` (`{:error, {:no_node_capacity, info}}`,
  "held, not failed": it starts when a node can take it or the operator raises the
  cap). Those are:

    * a follow-up of a ticket already under way whose earlier attempt reached the agent;
    * a provider that has no node path (Codex without credential sync, agy without
      its service-account key);
    * a run that is not in a podman container (bwrap-jailed, unsandboxed);
    * a dispatch without a private clone, or whose home clone holds uncommitted work
      or unpushed commits;
    * a workspace that sets `worker.placement: local_only` explicitly;
    * a run whose scoped git credential cannot be carried to a node.

  ## Configuration

    * `WARDMAST_POD_MODE` — `1`/`true`/`yes`/`on`.
    * `WARDMAST_INSTALL_ID` — the install id (`[a-z0-9]{16,64}`), or
    * `WARDMAST_INSTALL_ID_FILE` — a file holding it (a mounted Secret).

  Tests set `config :archeto, Archeto.PodMode, enabled: boolean, env: %{...}`.
  """

  @install_id_re ~r/\A[a-z0-9]{16,64}\z/

  @doc "True when this process runs in pod mode."
  @spec enabled?() :: boolean()
  def enabled? do
    case Keyword.fetch(config(), :enabled) do
      {:ok, value} when is_boolean(value) -> value
      _ -> Archeto.Env.pod_mode?(Keyword.get(config(), :env))
    end
  end

  @doc """
  The configured install id. `:none` outside pod mode or when none is configured
  (the data-home file is then used, as it always was); `{:error, message}` when one
  is configured but unusable: a malformed id must stop the boot, not be replaced by
  a fresh one that orphans the node containers.
  """
  @spec install_id() :: {:ok, String.t()} | :none | {:error, String.t()}
  def install_id do
    if enabled?(), do: configured_install_id(), else: :none
  end

  defp configured_install_id do
    case {env("WARDMAST_INSTALL_ID"), env("WARDMAST_INSTALL_ID_FILE")} do
      {id, _} when is_binary(id) and id != "" ->
        validate(String.trim(id), "WARDMAST_INSTALL_ID")

      {_, path} when is_binary(path) and path != "" ->
        case File.read(path) do
          {:ok, body} ->
            validate(String.trim(body), "WARDMAST_INSTALL_ID_FILE (#{path})")

          {:error, reason} ->
            {:error,
             "WARDMAST_INSTALL_ID_FILE #{path} is unreadable (#{:file.format_error(reason)})"}
        end

      _ ->
        :none
    end
  end

  defp validate(id, source) do
    if Regex.match?(@install_id_re, id),
      do: {:ok, id},
      else: {:error, "#{source} is not a valid install id (expected [a-z0-9]{16,64})"}
  end

  @doc """
  Why a deploy or self-update is refused here. One sentence, shared by the CLI, the
  REST route and the dashboard; the chart-specific upgrade wording (K8S deploy and
  doctor, bd-d7mksj) belongs to the caller that knows the release.
  """
  @spec update_refusal() :: String.t()
  def update_refusal, do: Archeto.Env.pod_mode_update_refusal()

  @doc """
  The `helm upgrade` command for `version` (K8S-7, bd-d7mksj), built from the release,
  namespace, chart and image the chart put in this pod's env (`Archeto.HelmUpgrade`).
  """
  @spec helm_command(String.t() | nil) :: String.t()
  def helm_command(version), do: Archeto.HelmUpgrade.command(version, Keyword.get(config(), :env))

  @doc """
  `update_refusal/0` plus the exact `helm upgrade` for `version`: what the REST route and
  the dashboard answer with, so a refusal still says how to update.
  """
  @spec update_instructions(String.t() | nil) :: String.t()
  def update_instructions(version),
    do: Archeto.HelmUpgrade.instructions(version, Keyword.get(config(), :env))

  @doc "Whether the server writes a log file. In pod mode it logs to stdout only."
  @spec log_to_file?() :: boolean()
  def log_to_file?, do: not enabled?()

  @doc "Coordinator PTY sessions need a local terminal host: unsupported in pod mode."
  @spec pty_sessions_supported?() :: boolean()
  def pty_sessions_supported?, do: not enabled?()

  defp env(name), do: Archeto.Env.get_from(Keyword.get(config(), :env) || System.get_env(), name)

  defp config, do: Application.get_env(:archeto, __MODULE__, [])
end
