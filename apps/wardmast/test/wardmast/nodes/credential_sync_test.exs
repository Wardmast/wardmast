defmodule Wardmast.Nodes.CredentialSyncTest do
  @moduledoc """
  SI9 (`docs/design/remote-workers.md` §21.3.3): what the primary does with the Codex login a
  node uploads under a run's credential grant. The bytes are capped, staged in a private
  file the primary owns, and handed to the unchanged `AuthSync.sync/2` against the
  operator's real login, whose trust rules stay the boundary; while the run's Worker lives
  its mirror (the run's copy on the primary, which a re-open's spec is built from) takes the
  bytes too, but only a login `sync/2` adopted or the source already holds (bd-ahodw3), and
  only of the account the mirror already holds (SI9a).
  """
  use ExUnit.Case, async: true

  alias Wardmast.Nodes.CredentialSync

  @moduletag :tmp_dir
  @moduletag :capture_log

  defp auth(refresh, last_refresh, account \\ "acct") do
    Jason.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => "id",
        "access_token" => "access-" <> refresh,
        "refresh_token" => refresh,
        "account_id" => account
      },
      "last_refresh" => last_refresh
    })
  end

  defp ago(seconds),
    do: DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.to_iso8601()

  setup %{tmp_dir: dir} do
    source = Path.join(dir, "operator/auth.json")
    mirror = Path.join(dir, "run-tmp/codex-home/auth.json")
    scratch = Path.join(dir, "data/node-credentials")
    File.mkdir_p!(Path.dirname(source))
    File.mkdir_p!(Path.dirname(mirror))

    seeded = auth("rt-0", ago(3600))
    File.write!(source, seeded)
    File.write!(mirror, seeded)

    owner = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(owner, :kill) end)

    live = %{run: "run-1", provider: "codex", source: source, mirror: mirror, owner: owner}
    orphan = %{live | mirror: nil, owner: nil}

    %{
      dir: dir,
      source: source,
      mirror: mirror,
      seeded: seeded,
      scratch: scratch,
      live: live,
      orphan: orphan
    }
  end

  defp accept(grant, body, ctx), do: CredentialSync.accept(grant, body, scratch: ctx.scratch)

  defp staged_files(ctx) do
    case File.ls(ctx.scratch) do
      {:ok, files} -> files
      {:error, :enoent} -> []
    end
  end

  test "the cap is 64 KiB" do
    assert CredentialSync.max_bytes() == 65_536
  end

  test "the source of a Codex run's login is the install's source home; no other provider has one" do
    previous = Application.fetch_env(:wardmast, :worker_codex_source_home)
    Application.put_env(:wardmast, :worker_codex_source_home, "/srv/operator-codex")

    try do
      assert CredentialSync.source("codex") == "/srv/operator-codex/auth.json"
      assert CredentialSync.source("claude") == nil
    after
      case previous do
        {:ok, v} -> Application.put_env(:wardmast, :worker_codex_source_home, v)
        :error -> Application.delete_env(:wardmast, :worker_codex_source_home)
      end
    end
  end

  describe "while the run's Worker lives" do
    test "a newer rotation is adopted into the source and lands in the mirror", ctx do
      rotated = auth("rt-1", ago(5))

      assert {:ok, :adopted} = accept(ctx.live, rotated, ctx)

      assert File.read!(ctx.source) == rotated
      assert File.read!(ctx.mirror) == rotated
      assert {:ok, %File.Stat{type: :regular, mode: mode}} = File.lstat(ctx.mirror)
      assert Bitwise.band(mode, 0o777) == 0o600
      # nothing is left staged, beside the mirror or in the scratch directory
      assert staged_files(ctx) == []
      assert File.ls!(Path.dirname(ctx.mirror)) == ["auth.json"]
    end

    test "the same login again changes nothing", ctx do
      assert {:ok, :unchanged} = accept(ctx.live, ctx.seeded, ctx)
      assert File.read!(ctx.source) == ctx.seeded
    end

    test "with the operator logged out (no source), the source is not recreated, and the " <>
           "superseded upload stays out of the mirror",
         ctx do
      File.rm!(ctx.source)
      rotated = auth("rt-1", ago(5))

      assert {:ok, :superseded} = accept(ctx.live, rotated, ctx)
      refute File.exists?(ctx.source)
      assert File.read!(ctx.mirror) == ctx.seeded
    end

    test "a mirror directory swapped for a link is not written through", ctx do
      elsewhere = Path.join(ctx.dir, "elsewhere")
      File.mkdir_p!(elsewhere)
      File.write!(Path.join(elsewhere, "auth.json"), "keep")
      home = Path.dirname(ctx.mirror)
      File.rm_rf!(home)
      File.ln_s!(elsewhere, home)
      rotated = auth("rt-1", ago(5))

      assert {:ok, :adopted} = accept(ctx.live, rotated, ctx)
      assert File.read!(ctx.source) == rotated
      assert File.read!(Path.join(elsewhere, "auth.json")) == "keep"
      assert File.ls!(elsewhere) == ["auth.json"]
    end

    test "a mirror that holds no login is not given one by a node (SI9a)", ctx do
      rotated = auth("rt-1", ago(5))

      File.write!(ctx.mirror, "not a login")
      assert {:ok, :adopted} = accept(ctx.live, rotated, ctx)
      assert File.read!(ctx.mirror) == "not a login"

      File.rm!(ctx.mirror)
      assert {:ok, :unchanged} = accept(ctx.live, rotated, ctx)
      refute File.exists?(ctx.mirror)
      assert File.ls!(Path.dirname(ctx.mirror)) == []
    end

    # `:adopted` and `:unchanged` speak for the source, not for the mirror: a source the
    # operator has since logged in to another account with, or one that is not a login at
    # all, takes another account's login. The run's mirror does not.
    test "a login of another account stays out of the mirror even when the source takes it (SI9a)",
         ctx do
      # the operator logged in to another account during the run
      File.write!(ctx.source, auth("rt-b0", ago(60), "other-acct"))
      other = auth("rt-b1", ago(5), "other-acct")

      assert {:ok, :adopted} = accept(ctx.live, other, ctx)
      assert File.read!(ctx.source) == other
      assert File.read!(ctx.mirror) == ctx.seeded

      assert {:ok, :unchanged} = accept(ctx.live, other, ctx)
      assert File.read!(ctx.mirror) == ctx.seeded

      # a source that is not a login adopts any account's
      File.write!(ctx.source, "not a login")
      forged = auth("rt-b2", ago(1), "other-acct")

      assert {:ok, :adopted} = accept(ctx.live, forged, ctx)
      assert File.read!(ctx.source) == forged
      assert File.read!(ctx.mirror) == ctx.seeded
      assert File.ls!(Path.dirname(ctx.mirror)) == ["auth.json"]
    end

    test "a grant whose owner has died is treated as an orphan's: the mirror is left alone",
         ctx do
      ref = Process.monitor(ctx.live.owner)
      Process.exit(ctx.live.owner, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :killed}
      rotated = auth("rt-1", ago(5))

      assert {:ok, :adopted} = accept(ctx.live, rotated, ctx)
      assert File.read!(ctx.source) == rotated
      assert File.read!(ctx.mirror) == ctx.seeded
    end
  end

  describe "after the Worker is gone (no mirror)" do
    test "the bytes are staged in a private scratch file, synced, and removed", ctx do
      rotated = auth("rt-1", ago(5))

      assert {:ok, :adopted} = accept(ctx.orphan, rotated, ctx)

      assert File.read!(ctx.source) == rotated
      # the mirror is not the run's any more: untouched
      assert File.read!(ctx.mirror) == ctx.seeded
      assert staged_files(ctx) == []
      assert {:ok, %File.Stat{type: :directory, mode: mode}} = File.lstat(ctx.scratch)
      assert Bitwise.band(mode, 0o777) == 0o700
    end
  end

  # The trust rules are `AuthSync`'s, unchanged (`Wardmast.Agents.Codex.AuthSyncTest`): an
  # upload is untrusted input to the operator's real login.
  describe "AuthSync's trust rules decide" do
    # A superseded upload stays out of the live run's mirror too (bd-ahodw3), whatever
    # superseded it: older, another account's, dated in the future, or the operator logged
    # out (above).
    test "an older login than the source is superseded", ctx do
      newer = auth("rt-2", ago(60))
      File.write!(ctx.source, newer)

      assert {:ok, :superseded} = accept(ctx.live, auth("rt-1", ago(600)), ctx)
      assert File.read!(ctx.source) == newer
      assert File.read!(ctx.mirror) == ctx.seeded
    end

    test "another account's login is superseded", ctx do
      assert {:ok, :superseded} = accept(ctx.live, auth("rt-x", ago(5), "other-acct"), ctx)
      assert File.read!(ctx.source) == ctx.seeded
      assert File.read!(ctx.mirror) == ctx.seeded
      assert staged_files(ctx) == []
    end

    test "a stamp far in the future is superseded", ctx do
      future = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

      assert {:ok, :superseded} = accept(ctx.live, auth("rt-1", future), ctx)
      assert File.read!(ctx.source) == ctx.seeded
      assert File.read!(ctx.mirror) == ctx.seeded
    end

    test "bytes that are not a login are invalid, and change nothing", ctx do
      for body <- ["not json", ~s({"tokens": {}}), ""] do
        assert {:ok, :invalid} = accept(ctx.live, body, ctx)
      end

      assert File.read!(ctx.source) == ctx.seeded
      assert File.read!(ctx.mirror) == ctx.seeded
      assert staged_files(ctx) == []
    end
  end

  test "a body over 64 KiB is refused before anything is written", ctx do
    huge = auth("rt-1", ago(5)) <> String.duplicate(" ", 65_536)

    assert {:error, :too_large} = accept(ctx.live, huge, ctx)
    assert File.read!(ctx.source) == ctx.seeded
    assert File.read!(ctx.mirror) == ctx.seeded
    refute File.exists?(ctx.scratch)
  end

  test "a scratch path that is not a real directory is a staging failure", ctx do
    File.mkdir_p!(Path.dirname(ctx.scratch))
    File.ln_s!(Path.join(ctx.dir, "elsewhere"), ctx.scratch)

    assert {:error, {:staging_failed, _}} = accept(ctx.orphan, auth("rt-1", ago(5)), ctx)
    assert File.read!(ctx.source) == ctx.seeded
  end
end
