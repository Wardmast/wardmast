defmodule WardmastCli.Cmd.ReleaseDeploy.AppUpdateTest do
  use ExUnit.Case, async: true

  alias WardmastCli.Cmd.ReleaseDeploy.AppUpdate

  @tag_name "v2.1.0"
  @platform "linux-x86_64"
  @asset "arbiter-v2.1.0-linux.tar.gz"
  @bytes "the release tarball"

  setup do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    Process.put(:arb_update_keys, [{"k1", pub}])
    {:ok, pub: pub, priv: priv}
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp sign(priv, tag, artifact) do
    :eddsa
    |> :crypto.sign(:none, AppUpdate.Manifest.statement(tag, artifact), [priv, :ed25519])
    |> Base.encode64()
  end

  defp artifact(priv, overrides \\ %{}) do
    base = %{
      "platform" => @platform,
      "asset" => @asset,
      "sha256" => sha(@bytes),
      "size" => byte_size(@bytes),
      "key_id" => "k1"
    }

    art = Map.merge(base, overrides)
    Map.put_new(art, "signature", sign(priv, @tag_name, art))
  end

  defp manifest(priv, art_overrides \\ %{}, top \\ %{}) do
    Map.merge(
      %{"schema" => 1, "tag" => @tag_name, "artifacts" => [artifact(priv, art_overrides)]},
      top
    )
  end

  describe "plan/3: what is refused before anything is downloaded" do
    test "accepts a signed manifest for this platform and a newer version", %{priv: priv} do
      assert {:ok, %{tag: @tag_name, artifact: art}} =
               AppUpdate.plan(manifest(priv), {:linux, "x86_64"}, "2.0.9")

      assert art.asset == @asset
      assert art.sha256 == sha(@bytes)
    end

    test "a bad signature is refused with a clear message", %{priv: priv} do
      other = :crypto.generate_key(:eddsa, :ed25519) |> elem(1)
      art = artifact(priv, %{"signature" => sign(other, @tag_name, artifact(priv))})
      m = %{"schema" => 1, "tag" => @tag_name, "artifacts" => [art]}

      assert {:error, :bad_signature, msg} = AppUpdate.plan(m, {:linux, "x86_64"}, "2.0.9")
      assert msg =~ "signature"
      assert msg =~ "refusing"
    end

    test "a statement altered after signing (swapped checksum) fails the signature", %{priv: priv} do
      signed = artifact(priv)

      m = %{
        "schema" => 1,
        "tag" => @tag_name,
        "artifacts" => [%{signed | "sha256" => sha("evil")}]
      }

      assert {:error, :bad_signature, _} = AppUpdate.plan(m, {:linux, "x86_64"}, "2.0.9")
    end

    test "a signed older release replayed under a newer tag fails the signature", %{priv: priv} do
      old = artifact(priv)
      m = %{"schema" => 1, "tag" => "v9.9.9", "artifacts" => [old]}
      assert {:error, :bad_signature, _} = AppUpdate.plan(m, {:linux, "x86_64"}, "2.0.9")
    end

    test "a key that is not pinned is refused and named", %{priv: priv} do
      m = manifest(priv, %{"key_id" => "rogue"})
      assert {:error, :unknown_key, msg} = AppUpdate.plan(m, {:linux, "x86_64"}, "2.0.9")
      assert msg =~ "rogue"
    end

    test "a build that pins no key refuses everything", %{priv: priv} do
      Process.put(:arb_update_keys, [])

      assert {:error, :no_pinned_key, msg} =
               AppUpdate.plan(manifest(priv), {:linux, "x86_64"}, "2.0.9")

      assert msg =~ "pins no update-signing key"
    end

    test "an unsigned artifact is refused", %{priv: priv} do
      art = artifact(priv) |> Map.delete("signature")
      m = %{"schema" => 1, "tag" => @tag_name, "artifacts" => [art]}
      assert {:error, :bad_signature, _} = AppUpdate.plan(m, {:linux, "x86_64"}, "2.0.9")
    end

    test "the wrong platform is refused, naming what the release has", %{priv: priv} do
      assert {:error, :wrong_platform, msg} =
               AppUpdate.plan(manifest(priv), {:darwin, "arm64"}, "2.0.9")

      assert msg =~ "darwin-arm64"
      assert msg =~ "linux-x86_64"
    end

    test "an apple silicon host is darwin-arm64 however the OS spells it", %{priv: priv} do
      assert {:error, :wrong_platform, msg} =
               AppUpdate.plan(manifest(priv), {:darwin, "aarch64"}, "2.0.9")

      assert msg =~ "darwin-arm64"
    end

    test "an older version is refused", %{priv: priv} do
      assert {:error, :older_version, msg} =
               AppUpdate.plan(manifest(priv), {:linux, "x86_64"}, "2.2.0")

      assert msg =~ "older"
      assert msg =~ "2.1.0"
      assert msg =~ "2.2.0"
    end

    test "the same version is refused as already current", %{priv: priv} do
      assert {:error, :already_current, msg} =
               AppUpdate.plan(manifest(priv), {:linux, "x86_64"}, "2.1.0")

      assert msg =~ "already"
    end

    test "a prerelease is refused", %{priv: priv} do
      assert {:error, :prerelease, _} =
               AppUpdate.plan(
                 manifest(priv, %{}, %{"prerelease" => true}),
                 {:linux, "x86_64"},
                 "2.0.0"
               )

      m = %{manifest(priv) | "tag" => "v2.1.0-rc1"}
      assert {:error, :prerelease, _} = AppUpdate.plan(m, {:linux, "x86_64"}, "2.0.0")
    end

    test "a malformed manifest is refused", %{priv: _priv} do
      assert {:error, :bad_manifest, _} =
               AppUpdate.plan(%{"tag" => @tag_name}, {:linux, "x86_64"}, "2.0.0")

      assert {:error, :bad_manifest, _} = AppUpdate.plan("nope", {:linux, "x86_64"}, "2.0.0")

      assert {:error, :bad_manifest, _} =
               AppUpdate.plan(
                 %{"schema" => 9, "tag" => @tag_name, "artifacts" => []},
                 {:linux, "x86_64"},
                 "2.0.0"
               )
    end

    test "an asset name that could escape the download directory is refused", %{priv: priv} do
      m = manifest(priv, %{"asset" => "../../etc/passwd"})
      assert {:error, :bad_manifest, _} = AppUpdate.plan(m, {:linux, "x86_64"}, "2.0.0")
    end
  end

  describe "verify_download/2" do
    test "accepts bytes matching the signed checksum and size", %{priv: priv} do
      {:ok, %{artifact: art}} = AppUpdate.plan(manifest(priv), {:linux, "x86_64"}, "2.0.0")
      assert :ok = AppUpdate.verify_download(art, @bytes)
    end

    test "a bad checksum is refused", %{priv: priv} do
      {:ok, %{artifact: art}} = AppUpdate.plan(manifest(priv), {:linux, "x86_64"}, "2.0.0")
      assert {:error, :bad_checksum, msg} = AppUpdate.verify_download(art, "tampered tarball!!")
      assert msg =~ "checksum"
      assert msg =~ sha(@bytes)
    end

    test "a size that disagrees is refused even if it were hashed alike", %{priv: priv} do
      {:ok, %{artifact: art}} = AppUpdate.plan(manifest(priv), {:linux, "x86_64"}, "2.0.0")
      assert {:error, :bad_checksum, _} = AppUpdate.verify_download(%{art | size: 1}, @bytes)
    end
  end

  describe "newer?/2" do
    test "compares numerically, not lexically" do
      assert AppUpdate.compare("v1.10.0", "1.9.0") == :gt
      assert AppUpdate.compare("v1.2.3", "1.2.3") == :eq
      assert AppUpdate.compare("v1.2.3", "v1.2.4") == :lt
      assert AppUpdate.compare("v1.2.3", "2026.7.0") == :lt
    end
  end
end
