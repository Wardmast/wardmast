defmodule Wardmast.Screenshots.Capture.SeedKit do
  @moduledoc """
  The plumbing the capture's offline caches share (`Capture.DepsCache`, the Mix deps; `Capture.NpmCache`,
  the npm `node_modules`): git with a timeout, hashing, running an argv through the sandbox, the
  server's proxy variables, exporting a commit and removing a tree a seed made read-only.

  Nothing here knows what is being cached. It is imported by both caches so their seeds run the
  same way: through the sandbox's `fetch_command/2` (the filesystem allowlist of a boot, network
  on), in an environment built from nothing.
  """

  alias Wardmast.Screenshots.Capture.AppProcess
  alias Wardmast.Worker.ReleaseEnv

  @git_timeout_ms 120_000
  @proxy_env ~w(HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy)

  @doc "The proxy variables the seeds may be given (never with a credential), by name."
  @spec proxy_env_names() :: [String.t()]
  def proxy_env_names, do: @proxy_env

  @doc """
  The trusted seed reaches the network the way the server does, but never with a proxy
  credential: a URL with userinfo (`user:pass@`) stays with the server.
  """
  @spec proxy_env() :: [{String.t(), String.t()}]
  def proxy_env do
    for name <- @proxy_env,
        value = System.get_env(name),
        value not in [nil, ""],
        not String.contains?(value, "@"),
        do: {name, value}
  end

  @doc "Runs `argv` (already wrapped by `wrap`) in `box.checkout` with `env`; `{:ok, output}` or `{:error, detail}`."
  @spec sandboxed(
          (list(), map() -> {:ok, list()} | {:error, term()}),
          [String.t()],
          map(),
          [{String.t(), String.t()}],
          pos_integer()
        ) :: {:ok, String.t()} | {:error, String.t()}
  def sandboxed(wrap, argv, box, env, timeout_ms) do
    case wrap.(argv, box) do
      {:ok, boxed} -> run(boxed, box.checkout, env, timeout_ms)
      {:error, reason} -> {:error, "the capture sandbox refused to run it: #{inspect(reason)}"}
    end
  end

  defp run(argv, cd, env, timeout_ms) do
    case AppProcess.start_link(%{argv: argv, cd: cd, env: env}) do
      {:ok, pid} ->
        try do
          case AppProcess.await_exit(pid, timeout_ms) do
            {:exited, 0, output} ->
              {:ok, output}

            {:exited, code, output} ->
              {:error, "exit #{code}: #{output}"}

            {:timeout, output} ->
              {:error, "timed out after #{div(timeout_ms, 1000)} s: #{output}"}
          end
        after
          AppProcess.stop(pid)
        end

      {:error, reason} ->
        {:error, "could not start it: #{inspect(reason)}"}
    end
  end

  @doc "`git -C repo args` with a timeout: `{output, status}`."
  @spec git(String.t(), [String.t()]) :: {String.t(), non_neg_integer()}
  def git(repo, args) do
    task =
      Task.async(fn ->
        case System.find_executable("git") do
          nil -> {"git: not found", 127}
          git -> ReleaseEnv.cmd(git, ["-C", repo | args], stderr_to_stdout: true)
        end
      end)

    case Task.yield(task, @git_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {"git timed out after #{@git_timeout_ms} ms", 124}
    end
  end

  @doc "`git archive` of `sha` in `repo` extracted into `src` (no `.git`); `work` holds the tarball."
  @spec export(String.t(), String.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def export(repo, sha, work, src) do
    tar = Path.join(work, "tree.tar")

    with {_, 0} <- git(repo, ["archive", "--format=tar", "-o", tar, sha]),
         {_, 0} <- ReleaseEnv.cmd("tar", ["-xf", tar, "-C", src], stderr_to_stdout: true) do
      File.rm(tar)
      :ok
    else
      {output, _} -> {:error, "could not export #{String.slice(sha, 0, 12)}: #{tail(output)}"}
    end
  end

  @doc "Lowercase hex SHA-256."
  @spec digest(binary()) :: String.t()
  def digest(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  @doc "A short random token for work directories."
  @spec token() :: String.t()
  def token, do: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  @doc "The last 1500 characters of `text`, trimmed."
  @spec tail(term()) :: String.t()
  def tail(text) when is_binary(text), do: text |> String.trim() |> String.slice(-1500, 1500)
  def tail(other), do: inspect(other)

  @doc "Removes a tree, making it writable first (a compiled or installed tree can be read-only)."
  @spec force_rm_rf(String.t()) :: :ok
  def force_rm_rf(path) do
    if File.exists?(path) do
      _ = ReleaseEnv.cmd("chmod", ["-R", "u+rwX", path], stderr_to_stdout: true)
      File.rm_rf(path)
    end

    :ok
  end
end
