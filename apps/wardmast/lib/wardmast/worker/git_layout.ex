defmodule Wardmast.Worker.GitLayout do
  @moduledoc """
  Which git layout a worker checkout gets (bd-4wy1w1, P5 of
  `docs/design/podman-worker-containers.md`):

    * `:linked_worktree` (layout A) — `git worktree add`, registered in the
      main repo, sharing its refs, config and hooks. Every bwrap-jailed and
      unjailed worker.
    * `:private_clone` (layout B, `Wardmast.Worker.PrivateClone`) — its own
      `.git`, the main repo's objects borrowed read-only. A container worker:
      mounting a linked worktree into a container means mounting the main
      repo's shared `refs/` and `logs/` read-write, which lets the worker
      rewrite any sibling's branch (the P1 spike's probe).

  The layout follows the sandbox backend of the `SecurityPolicy` the spawn
  resolves (`sandbox.backend: podman` → `:private_clone`), so a checkout and
  the sandbox it is mounted into cannot disagree.
  """

  alias Wardmast.Agents.SecurityPolicy
  alias Wardmast.Worker.PrivateClone

  @type t :: :linked_worktree | :private_clone

  @doc "The layout for a spawn under `policy`."
  @spec for_policy(SecurityPolicy.t()) :: t()
  def for_policy(%SecurityPolicy{} = policy) do
    case SecurityPolicy.sandbox_backend(policy) do
      :podman -> :private_clone
      _ -> :linked_worktree
    end
  end

  @doc """
  The layout of the checkout that already exists at `path` (`nil`: nothing there, or a
  stub with no `.git`): `:linked_worktree` when `.git` is the `gitdir:` file `git worktree
  add` writes, `:private_clone` when it is a real directory (`PrivateClone.clone?/1`).

  `sandbox.backend: auto` (bd-56z2wz) never changes it: the same dir name cannot be a
  linked worktree for one run and a private clone for the next, whose stale records make
  the second fail the tamper check (bd-1h0zhg).
  """
  @spec existing(Path.t() | nil) :: t() | nil
  def existing(path) when is_binary(path) do
    case File.lstat(Path.join(path, ".git")) do
      {:ok, %File.Stat{type: :directory}} -> :private_clone
      {:ok, %File.Stat{type: :regular}} -> :linked_worktree
      {:ok, %File.Stat{type: :symlink}} -> if PrivateClone.clone?(path), do: :private_clone
      _ -> nil
    end
  end

  def existing(_path), do: nil

  @doc """
  `policy`, with an `auto` backend (bd-56z2wz) fixed to what the checkout at `path` already
  is: a private clone is a container, a linked worktree is bwrap, no checkout yet the
  `local_backend`. A pass that works in an existing checkout (a merge-queue fix or conflict
  pass, a ReviewGate fix round) runs where that checkout lives, so it never changes the
  layout at the dir. Any other policy is returned unchanged.
  """
  @spec concretize(SecurityPolicy.t(), Path.t() | nil) :: SecurityPolicy.t()
  def concretize(%SecurityPolicy{} = policy, path),
    do: SecurityPolicy.concretize(policy, existing(path) || :local)

  @doc """
  `for_workspace/3` for a pass in the existing checkout at `path`: under `auto` the layout
  that checkout already has. Accepts optional `provider:` / `model:` / `family:` to apply
  any `sandbox.families` override.
  """
  @spec for_checkout(term(), String.t() | nil, Path.t() | nil, keyword()) :: t()
  def for_checkout(workspace, repo, path, opts \\ []) do
    workspace
    |> SecurityPolicy.resolve(%{}, repo)
    |> apply_family_opt(opts)
    |> concretize(path)
    |> for_policy()
  end

  defp apply_family_opt(policy, opts) do
    case Keyword.get(opts, :family) do
      nil ->
        SecurityPolicy.for_subject(
          policy,
          Keyword.get(opts, :provider),
          Keyword.get(opts, :model)
        )

      family ->
        SecurityPolicy.for_family(policy, family)
    end
  end

  @doc """
  The layout a ReviewGate reviewer's checkout gets under `policy` (bd-7ays3v):
  `:private_clone` when the review may run in a container
  (`SecurityPolicy.review_container?/2`: `sandbox.backend` or
  `sandbox.review_backend` is podman), else `:linked_worktree`. The merge
  queue's fix and conflict passes need no counterpart: they run under the
  implement backend, so `for_policy/1` is already theirs.
  """
  @spec for_review_policy(SecurityPolicy.t(), atom() | String.t() | nil) :: t()
  def for_review_policy(%SecurityPolicy{} = policy, provider \\ nil),
    do:
      if(SecurityPolicy.review_container?(policy, provider),
        do: :private_clone,
        else: :linked_worktree
      )

  @doc """
  `for_review_policy/2` for the policy a reviewer in `workspace` and `repo`
  resolves (`SecurityPolicy.resolve/3`), optionally scoped to `(provider, model)`.
  """
  @spec for_review_workspace(
          term(),
          String.t() | nil,
          atom() | String.t() | nil,
          String.t() | nil
        ) :: t()
  def for_review_workspace(workspace, repo \\ nil, provider \\ nil, model \\ nil) do
    workspace
    |> SecurityPolicy.resolve(%{}, repo)
    |> SecurityPolicy.for_subject(provider, model)
    |> for_review_policy(provider)
  end

  @doc """
  The layout for a spawn in `workspace` (a struct, a config-bearing map or
  `nil`), scoped to `repo`, a per-dispatch security `override`, and optional
  `(provider, model)` for family overrides (`SecurityPolicy.resolve/3`).
  """
  @spec for_workspace(
          term(),
          String.t() | nil,
          map(),
          atom() | String.t() | nil,
          String.t() | nil
        ) :: t()
  def for_workspace(workspace, repo \\ nil, override \\ %{}, provider \\ nil, model \\ nil) do
    workspace
    |> SecurityPolicy.resolve(override, repo)
    |> SecurityPolicy.for_subject(provider, model)
    |> for_policy()
  end
end
