defmodule Wardmast.Nodes.CredentialSync do
  @moduledoc """
  The primary's half of a remote run's credential carry-back (SI9,
  `docs/design/remote-workers.md` §21.3.3).

  A Codex run on a node keeps its live copy of the ChatGPT login on the node's tmpfs, and
  the CLI rotates the refresh token there. The node uploads the new bytes
  (`PUT /nodes/runs/:run/credentials/codex`, `WardmastWeb.NodeCredentialController`) under
  the run's **credential grant** (`Wardmast.Nodes.Session.credential_grant/3`), which names
  the operator's real login (`source`) and, while the run's Worker lives, the run's
  **mirror** on the primary (`<run tmp>/codex-home/auth.json`): paths the primary
  computed, never read from a request. `accept/3` then:

    1. refuses a body over `max_bytes/0` (64 KiB);
    2. **stages** it in a private file the primary owns (a 0600 file, created exclusively,
       in a 0700 scratch directory under the data home) and calls the unchanged
       **`AuthSync.sync(source, staged)`**, whose trust rules stay the boundary: adopted
       only while the source exists, for the same account, strictly newer and at most five
       minutes ahead of this host's clock. The staged file is removed afterwards;
    3. while the Worker lives, also writes the bytes to its mirror (an exclusive temp file
       beside it, `rename/2`d over it, never through a link), because the mirror *is* the
       run's copy on the primary: a re-open's spec carries it after `sync` and `pull`
       (`ContainerSpawn.remote_spec/3`), and `AuthSync.Reaper` and the teardown sync it.
       The mirror takes them only when `sync/2` adopted them or the source already holds
       them (`:adopted` or `:unchanged`, bd-ahodw3), and only when they are a login of the
       account the mirror already holds (`AuthSync.same_account?/2`, SI9a). A superseded
       upload (older, dated in the future, another account's, or any while the operator is
       logged out) and an `:invalid` one leave the mirror as it was; a re-open's `pull`
       then replaces it with a strictly newer source.

  The sync reads the staged copy, never the mirror, so a carry-back does not depend on the
  mirror's directory, which `RunTmp.Reaper` removes once the Worker is gone; that is also
  why an orphaned grant (no mirror) loses nothing. The newest login wins, so it does not
  matter whether a late upload lands before or after a reaper's or a re-open's sync.
  """

  alias Wardmast.Agents.Codex.AuthSync
  alias Wardmast.Agents.Codex.ConfigDir, as: CodexConfigDir

  # The same cap the run spec's `secrets` and `secret_files` have (`NodeAgent.RunSpec`).
  @max_bytes 64 * 1024

  @doc "The largest upload `accept/3` takes: 64 KiB."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The operator's real login a run of `provider` carries a copy of: Codex's
  `<source home>/auth.json` (`Wardmast.Agents.Codex.ConfigDir.source_home/0`, one per
  install). `nil` for a provider whose login a run never rotates.
  """
  @spec source(String.t()) :: Path.t() | nil
  def source("codex"), do: Path.join(CodexConfigDir.source_home(), "auth.json")
  def source(_provider), do: nil

  @doc """
  Carry `body` (what the node uploaded) back under `grant` (see the moduledoc):
  `{:ok, result}` with `AuthSync.sync/2`'s verdict (`:adopted`, `:unchanged`,
  `:superseded` or `:invalid`), `{:error, :too_large}` past `max_bytes/0`, or
  `{:error, {:staging_failed, reason}}`. Option `:scratch`: the staging directory
  (default `<data home>/node-credentials`).
  """
  @spec accept(map(), binary(), keyword()) ::
          {:ok, AuthSync.sync_result()} | {:error, :too_large | {:staging_failed, term()}}
  def accept(%{source: source} = grant, body, opts \\ [])
      when is_binary(source) and is_binary(body) do
    if byte_size(body) > @max_bytes do
      {:error, :too_large}
    else
      scratch = Keyword.get_lazy(opts, :scratch, &scratch/0)

      with {:ok, staged} <- stage(scratch, body) do
        try do
          result = AuthSync.sync(source, staged)
          # Only a login AuthSync trusts reaches the mirror: a :superseded upload (older,
          # future-stamped or another account's) must not become the run's re-open credential.
          if result in [:adopted, :unchanged], do: refresh_mirror(grant, body)
          {:ok, result}
        after
          File.rm(staged)
        end
      end
    end
  end

  defp scratch, do: Path.join(Wardmast.Env.data_home(), "node-credentials")

  # The staged name is the primary's own (a unique integer): nothing of the request is in it.
  # sobelow_skip ["Traversal.FileModule"]
  defp stage(dir, body) do
    path = Path.join(dir, "codex-#{System.unique_integer([:positive])}.json")

    with :ok <- private_dir(dir),
         :ok <- write_new(path, body) do
      {:ok, path}
    else
      {:error, reason} -> {:error, {:staging_failed, reason}}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp private_dir(dir) do
    with :ok <- File.mkdir_p(dir),
         true <- real_dir?(dir) || {:error, :not_a_directory} do
      File.chmod(dir, 0o700)
    end
  end

  # While the run's Worker lives, its mirror takes the bytes too. A grant that still names
  # a Worker which has just died (its session has not heard yet) is an orphan's: the
  # Worker's run tmp dir, and the mirror in it, are about to be removed.
  defp refresh_mirror(%{mirror: mirror, owner: owner}, body)
       when is_binary(mirror) and is_pid(owner) do
    if Process.alive?(owner) and real_dir?(Path.dirname(mirror)) and same_account?(mirror, body),
      do: replace(mirror, body),
      else: :ok
  end

  defp refresh_mirror(_grant, _body), do: :ok

  # SI9a: the mirror takes only a login of the account it already holds. `:adopted` and
  # `:unchanged` speak for the source, not for the mirror: a source that is not a login
  # adopts any account's (`AuthSync`'s rule), and the operator may have logged in to another
  # account since the run began. Neither must make a node's upload for another account the
  # run's copy a re-open's spec carries. A mirror that is missing, not a regular file or not
  # a login has no account to match, so it takes nothing.
  # sobelow_skip ["Traversal.FileModule"]
  defp same_account?(mirror, body) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(mirror),
         {:ok, current} <- File.read(mirror) do
      AuthSync.same_account?(body, current)
    else
      _ -> false
    end
  end

  # `:exclusive` refuses a name that exists (a planted link included) and `rename/2`
  # replaces a link at `path` rather than following it.
  # sobelow_skip ["Traversal.FileModule"]
  defp replace(path, body) do
    tmp = "#{path}.arb-#{System.unique_integer([:positive])}"

    with :ok <- write_new(tmp, body),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      error ->
        _ = File.rm(tmp)
        error
    end
  end

  # The mode is tightened before a byte of the login is written, through the open handle.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_new(path, body) do
    with {:ok, io} <- File.open(path, [:write, :exclusive, :binary]) do
      result = with :ok <- File.chmod(path, 0o600), do: IO.binwrite(io, body)
      :ok = File.close(io)
      if result != :ok, do: File.rm(path)
      result
    end
  end

  defp real_dir?(dir), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(dir))
end
