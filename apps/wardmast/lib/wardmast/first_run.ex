defmodule Wardmast.FirstRun do
  @moduledoc """
  The first-run wizard's installation-level state (`WardmastWeb.FirstRunLive`).

  The wizard is offered to an installation that has no workspace. How it ended
  is the only thing persisted (`Wardmast.Settings.first_run_wizard/0`:
  `"completed"` or `"skipped"`); every step's own progress is *derived* from the
  records the step wrote (a workspace, a `repo_paths` entry, a tracker type, a
  provider account, a ticket), which is what lets a step be left and resumed
  without creating a duplicate.

    * `needs_wizard?/0` — no workspace, and neither finished nor skipped. The
      dashboard leads to the wizard on this alone, so an installation with any
      workspace is never redirected, whatever the recorded state.
    * `redirect?/0` — `needs_wizard?/0` behind the `:first_run_redirect`
      application switch (default on; the test config turns it off so the
      dashboard's own tests, which run on an empty database, are not led away).
    * `detect_repo/1` — what the repo step shows before registering a checkout:
      its remote, default branch and toolchain file.
  """

  alias Wardmast.Settings
  alias Wardmast.Tasks.Workspace

  require Ash.Query

  @toolchain_files ~w(.tool-versions mise.toml .mise.toml .nvmrc .node-version .python-version
                      rust-toolchain.toml rust-toolchain go.mod)

  @type state :: :completed | :skipped | nil

  @doc "How the wizard ended, or `nil` when it has not been finished or skipped."
  @spec state() :: state()
  def state do
    case Settings.first_run_wizard() do
      "completed" -> :completed
      "skipped" -> :skipped
      _ -> nil
    end
  end

  @spec complete() :: {:ok, :completed} | {:error, term()}
  def complete, do: record("completed", :completed)

  @spec skip() :: {:ok, :skipped} | {:error, term()}
  def skip, do: record("skipped", :skipped)

  @doc "Forget the outcome so the wizard can be walked again (Settings → reopen)."
  @spec reopen() :: {:ok, nil} | {:error, term()}
  def reopen, do: record(nil, nil)

  defp record(value, state) do
    case Settings.set_first_run_wizard(value) do
      {:ok, _} -> {:ok, state}
      {:error, _} = error -> error
    end
  end

  @doc "Whether any workspace exists."
  @spec workspace_exists?() :: boolean()
  def workspace_exists? do
    Workspace |> Ash.Query.limit(1) |> Ash.read!() != []
  end

  @doc "No workspace yet and the wizard neither finished nor skipped."
  @spec needs_wizard?() :: boolean()
  def needs_wizard?, do: state() == nil and not workspace_exists?()

  @doc "Whether the dashboard should lead to the wizard now. See the moduledoc."
  @spec redirect?() :: boolean()
  def redirect? do
    Application.get_env(:wardmast, :first_run_redirect, true) == true and needs_wizard?()
  end

  @doc """
  Inspect a checkout before it is registered.

  `{:ok, %{name, path, remote, default_branch, toolchain_file}}` where `remote`
  and `toolchain_file` are `nil` when there is none, or `{:error, message}` with
  text that says what to do about it.
  """
  @spec detect_repo(String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def detect_repo(input) do
    path = input |> to_string() |> String.trim()

    cond do
      path == "" ->
        {:error, "Enter the path of a git checkout, e.g. ~/dev/my-project."}

      System.find_executable("git") == nil ->
        {:error, "git is not on the server's PATH. Install git, then try again."}

      true ->
        path |> Path.expand() |> inspect_checkout()
    end
  end

  defp inspect_checkout(path) do
    cond do
      not File.dir?(path) ->
        {:error,
         "#{path} doesn't exist (or isn't a directory). Check the path, or clone the repo there first."}

      git(path, ["rev-parse", "--is-inside-work-tree"]) != {:ok, "true"} ->
        {:error,
         "#{path} isn't a git checkout. Run `git init` there (or clone the repo) and try again."}

      true ->
        {:ok, checkout_info(path)}
    end
  end

  defp checkout_info(path) do
    root =
      case git(path, ["rev-parse", "--show-toplevel"]) do
        {:ok, top} when top != "" -> top
        _ -> path
      end

    %{
      name: Path.basename(root),
      path: root,
      remote: remote(root),
      default_branch: default_branch(root),
      toolchain_file: Enum.find(@toolchain_files, &File.regular?(Path.join(root, &1)))
    }
  end

  defp remote(root) do
    case git(root, ["remote", "get-url", "origin"]) do
      {:ok, url} when url != "" -> redact_userinfo(url)
      _ -> nil
    end
  end

  # A remote may embed a token (`https://user:token@host/…`). The wizard shows
  # the remote on screen, so the userinfo is dropped here, at the source.
  defp redact_userinfo(url), do: Regex.replace(~r{^(https?://)[^/@]+@}, url, "\\1")

  # origin/HEAD is what the forge calls the default branch; a checkout that was
  # never fetched from one falls back to the branch it is on, then to `main`.
  defp default_branch(root) do
    with :error <- symbolic(root, "refs/remotes/origin/HEAD", "origin/"),
         :error <- symbolic(root, "HEAD", nil) do
      "main"
    else
      {:ok, branch} -> branch
    end
  end

  defp symbolic(root, ref, strip_prefix) do
    case git(root, ["symbolic-ref", "--short", ref]) do
      {:ok, name} when name != "" -> {:ok, String.replace_prefix(name, strip_prefix || "", "")}
      _ -> :error
    end
  end

  defp git(dir, args) do
    case System.cmd("git", ["-C", dir | args], stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, _} -> {:error, String.trim(out)}
    end
  rescue
    _ -> {:error, "git failed"}
  end
end
