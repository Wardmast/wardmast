defmodule Wardmast.Worker.WorktreeLinkedConversionTest do
  @moduledoc """
  A container is never handed a linked worktree (layout A). A Gemini implementer
  that ran on the local host leaves one, and a fix round routed to a container
  must still start: `Worktree.convert_linked_to_clone/2` rebuilds a clean, pushed
  linked worktree as a private clone of the same branch and head, and refuses
  (touching nothing) anything that could lose work.
  """
  # async: false: the fixture points the worktree root (Application env) at a
  # private directory.
  use ExUnit.Case, async: false

  alias Wardmast.Test.GitFixture
  alias Wardmast.Worker.PrivateClone
  alias Wardmast.Worker.Worktree

  import GitFixture, only: [git!: 2, commit!: 3]

  @branch "feature/bd-linked-gemini"

  setup do
    ctx = GitFixture.forge_and_checkout(%{"README.md" => "readme\n"})
    {:ok, linked} = Worktree.create(ctx.checkout, @branch, "main")
    commit!(linked, %{"lib/a.ex" => "a\n"}, "gemini work")
    git!(linked, ["push", "-q", "origin", @branch])
    Map.put(ctx, :linked, linked)
  end

  # Every file under `dir` with its bytes, `.git` metadata included.
  defp snapshot(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.sort()
    |> Map.new(fn p ->
      case File.lstat(p) do
        {:ok, %File.Stat{type: :regular}} -> {p, File.read!(p)}
        {:ok, %File.Stat{type: type}} -> {p, type}
      end
    end)
  end

  describe "convert_linked_to_clone/2" do
    test "a clean, pushed linked worktree becomes a private clone of the same branch and head",
         ctx do
      head = git!(ctx.linked, ["rev-parse", "HEAD"])
      refute PrivateClone.clone?(ctx.linked)

      assert {:ok, path} = Worktree.convert_linked_to_clone(ctx.linked, base: "main")

      assert path == ctx.linked
      assert PrivateClone.clone?(path)
      assert File.dir?(Path.join(path, ".git"))
      assert PrivateClone.main_repo(path) == Path.expand(ctx.checkout)
      assert git!(path, ["rev-parse", "--abbrev-ref", "HEAD"]) == @branch
      assert git!(path, ["rev-parse", "HEAD"]) == head
      assert File.read!(Path.join(path, "lib/a.ex")) == "a\n"
      assert {:ok, _mounts} = PrivateClone.mounts(path)

      # The main repo no longer lists it as a linked worktree.
      refute git!(ctx.checkout, ["worktree", "list", "--porcelain"]) =~ path
    end

    test "is a no-op for a path that already is a private clone", ctx do
      assert {:ok, path} = Worktree.convert_linked_to_clone(ctx.linked, base: "main")
      before = snapshot(path)
      assert {:ok, ^path} = Worktree.convert_linked_to_clone(path, base: "main")
      assert snapshot(path) == before
    end

    test "stale ledger and identity records of an older layout are cleared", ctx do
      # An earlier private clone at this leaf, moved aside by hand: its ledger
      # entry and identity record survive, and a linked worktree is then
      # provisioned over them (the state `settle/1` reads as a tampered clone).
      :ok = Worktree.cleanup(ctx.linked)
      {:ok, clone} = PrivateClone.create(ctx.checkout, @branch, "main")
      assert {:ok, _} = PrivateClone.sync_back(clone)
      File.rm_rf!(clone)
      git!(ctx.checkout, ["worktree", "add", "-q", clone, @branch])
      assert {:error, {:tampered, _}} = PrivateClone.settle(clone)

      assert {:ok, ^clone} = Worktree.convert_linked_to_clone(clone, base: "main")

      assert PrivateClone.verify(clone) == :ok
      assert PrivateClone.settle(clone) == :ok
      assert {:ok, _} = PrivateClone.mounts(clone)
    end

    test "a worktree with uncommitted changes is left byte-for-byte untouched", ctx do
      File.write!(Path.join(ctx.linked, "lib/a.ex"), "edited\n")
      File.write!(Path.join(ctx.linked, "scratch.txt"), "wip\n")
      before = snapshot(ctx.linked)
      registered = git!(ctx.checkout, ["worktree", "list", "--porcelain"])

      assert {:error, {:linked_worktree_not_converted, path, :uncommitted_changes}} =
               Worktree.convert_linked_to_clone(ctx.linked, base: "main")

      assert path == ctx.linked
      assert snapshot(ctx.linked) == before
      assert git!(ctx.checkout, ["worktree", "list", "--porcelain"]) == registered
      refute PrivateClone.clone?(ctx.linked)
    end

    test "a worktree whose HEAD is not on the remote is left untouched", ctx do
      commit!(ctx.linked, %{"lib/b.ex" => "b\n"}, "local only")
      before = snapshot(ctx.linked)

      assert {:error, {:linked_worktree_not_converted, _, :head_not_pushed}} =
               Worktree.convert_linked_to_clone(ctx.linked, base: "main")

      assert snapshot(ctx.linked) == before
      refute PrivateClone.clone?(ctx.linked)
    end

    test "a branch the remote does not have is not pushed", ctx do
      git!(ctx.linked, ["push", "-q", "origin", "--delete", @branch])
      before = snapshot(ctx.linked)

      assert {:error, {:linked_worktree_not_converted, _, :head_not_pushed}} =
               Worktree.convert_linked_to_clone(ctx.linked, base: "main")

      assert snapshot(ctx.linked) == before
    end

    test "a worktree stopped mid-rebase is left untouched", ctx do
      git!(ctx.linked, ["checkout", "-q", "--detach"])

      File.mkdir_p!(
        Path.join(git!(ctx.linked, ["rev-parse", "--absolute-git-dir"]), "rebase-merge")
      )

      before = snapshot(ctx.linked)

      assert {:error, {:linked_worktree_not_converted, _, reason}} =
               Worktree.convert_linked_to_clone(ctx.linked, base: "main")

      assert reason in [:operation_in_progress, :detached_head]
      assert snapshot(ctx.linked) == before
    end

    test "a detached HEAD is refused", ctx do
      git!(ctx.linked, ["checkout", "-q", "--detach"])
      before = snapshot(ctx.linked)

      assert {:error, {:linked_worktree_not_converted, _, :detached_head}} =
               Worktree.convert_linked_to_clone(ctx.linked, base: "main")

      assert snapshot(ctx.linked) == before
    end

    test "a plain directory is not a linked worktree", ctx do
      plain = Path.join(ctx.worktree_root, "plain")
      File.mkdir_p!(plain)

      assert {:error, {:linked_worktree_not_converted, ^plain, :not_a_linked_worktree}} =
               Worktree.convert_linked_to_clone(plain, base: "main")
    end
  end
end
