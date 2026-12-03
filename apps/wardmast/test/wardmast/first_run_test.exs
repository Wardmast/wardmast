defmodule Wardmast.FirstRunTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.FirstRun
  alias Wardmast.Tasks.Workspace

  @moduletag :tmp_dir

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    out
  end

  defp make_repo(dir, opts \\ []) do
    File.mkdir_p!(dir)
    git!(dir, ["init", "-q", "-b", Keyword.get(opts, :branch, "trunk")])
    git!(dir, ["config", "user.email", "t@example.com"])
    git!(dir, ["config", "user.name", "T"])
    File.write!(Path.join(dir, "README.md"), "hi\n")
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-q", "-m", "init"])
    dir
  end

  describe "state" do
    test "a fresh install has no recorded state and needs the wizard" do
      assert FirstRun.state() == nil
      assert FirstRun.needs_wizard?()
    end

    test "completed and skipped both stop it coming back; reopen clears the record" do
      assert {:ok, :skipped} = FirstRun.skip()
      assert FirstRun.state() == :skipped
      refute FirstRun.needs_wizard?()

      assert {:ok, :completed} = FirstRun.complete()
      assert FirstRun.state() == :completed
      refute FirstRun.needs_wizard?()

      assert {:ok, nil} = FirstRun.reopen()
      assert FirstRun.state() == nil
      assert FirstRun.needs_wizard?()
    end

    test "any workspace means an existing install: never needs the wizard" do
      {:ok, _} = Ash.create(Workspace, %{name: "existing", prefix: "ex"})
      assert FirstRun.state() == nil
      refute FirstRun.needs_wizard?()
    end

    test "redirect?/0 honours the :first_run_redirect switch" do
      original = Application.get_env(:wardmast, :first_run_redirect)
      on_exit(fn -> Application.put_env(:wardmast, :first_run_redirect, original) end)

      Application.put_env(:wardmast, :first_run_redirect, false)
      refute FirstRun.redirect?()

      Application.put_env(:wardmast, :first_run_redirect, true)
      assert FirstRun.redirect?()

      {:ok, _} = Ash.create(Workspace, %{name: "existing", prefix: "ex"})
      refute FirstRun.redirect?()
    end
  end

  describe "detect_repo/1" do
    test "reports name, remote, default branch and toolchain file", %{tmp_dir: tmp} do
      repo = make_repo(Path.join(tmp, "my-project"))
      git!(repo, ["remote", "add", "origin", "https://example.com/acme/my-project.git"])
      File.write!(Path.join(repo, ".tool-versions"), "elixir 1.17.0\n")

      assert {:ok, info} = FirstRun.detect_repo(repo)
      assert info.name == "my-project"
      assert info.path == repo
      assert info.remote == "https://example.com/acme/my-project.git"
      assert info.default_branch == "trunk"
      assert info.toolchain_file == ".tool-versions"
    end

    test "default branch comes from origin/HEAD when there is one", %{tmp_dir: tmp} do
      repo = make_repo(Path.join(tmp, "r"))
      git!(repo, ["update-ref", "refs/remotes/origin/develop", "HEAD"])
      git!(repo, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/develop"])

      assert {:ok, %{default_branch: "develop"}} = FirstRun.detect_repo(repo)
    end

    test "no remote and no toolchain file are reported as nil, not an error", %{tmp_dir: tmp} do
      repo = make_repo(Path.join(tmp, "bare-bones"))
      assert {:ok, %{remote: nil, toolchain_file: nil}} = FirstRun.detect_repo(repo)
    end

    test "a token embedded in the remote URL is never reported", %{tmp_dir: tmp} do
      repo = make_repo(Path.join(tmp, "tok"))
      git!(repo, ["remote", "add", "origin", "https://u:s3cr3t@example.com/a/b.git"])

      assert {:ok, %{remote: "https://example.com/a/b.git"}} = FirstRun.detect_repo(repo)
    end

    test "a missing directory is an actionable error", %{tmp_dir: tmp} do
      assert {:error, msg} = FirstRun.detect_repo(Path.join(tmp, "nope"))
      assert msg =~ "doesn't exist"
    end

    test "a directory that is not a git checkout is an actionable error" do
      # Outside the worktree: the suite's own tmp_dir sits inside a git repo.
      dir = Path.join(System.tmp_dir!(), "first-run-plain-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      assert {:error, msg} = FirstRun.detect_repo(dir)
      assert msg =~ "git init"
    end

    test "blank input is an error" do
      assert {:error, _} = FirstRun.detect_repo("  ")
    end
  end
end
