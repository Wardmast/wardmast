defmodule WardmastCli.Cmd.ReleaseDeploy.SignUpdateManifestScriptTest do
  # Runs the release workflow's real signing script and feeds its output to the
  # real verifier: the two implementations must agree byte for byte on what is
  # signed, or no release would ever verify.
  use ExUnit.Case, async: true

  alias WardmastCli.Cmd.ReleaseDeploy.AppUpdate

  @script Path.expand("../../../../../../scripts/sign-update-manifest.sh", __DIR__)
  # PKCS#8 prefix of a raw 32-byte Ed25519 seed.
  @pkcs8_prefix Base.decode16!("302E020100300506032B657004220420")

  @moduletag :signing_script

  setup do
    dir = Path.join(System.tmp_dir!(), "arb-sign-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {pub, seed} = :crypto.generate_key(:eddsa, :ed25519)
    der = @pkcs8_prefix <> seed

    pem =
      "-----BEGIN PRIVATE KEY-----\n" <>
        (der |> Base.encode64() |> String.replace(~r/.{1,64}/, "\\0\n")) <>
        "-----END PRIVATE KEY-----\n"

    {:ok, dir: dir, pub: pub, pem: pem}
  end

  defp run_script(dir, tag, env) do
    out = Path.join(dir, "update.json")
    # The script's `mktemp -d` honours $TMPDIR; the inherited one may be a
    # directory this process cannot write to (a sandboxed run), so give it its own.
    scratch =
      Path.join(System.tmp_dir!(), "arb-sign-scratch-#{System.unique_integer([:positive])}")

    File.mkdir_p!(scratch)
    on_exit(fn -> File.rm_rf(scratch) end)

    {text, code} =
      System.cmd(@script, [tag, dir, out],
        env: [{"TMPDIR", scratch} | env],
        stderr_to_stdout: true
      )

    {text, code, out}
  end

  test "a manifest signed by the script verifies with the pinned public key",
       %{dir: dir, pub: pub, pem: pem} do
    if is_nil(System.find_executable("openssl")), do: flunk("openssl is required")
    tarball = "release tarball bytes"
    File.write!(Path.join(dir, "arbiter-v3.0.0-linux.tar.gz"), tarball)
    File.write!(Path.join(dir, "arbiter-v3.0.0-darwin-arm64.tar.gz"), "mac bytes")

    {text, 0, out} =
      run_script(dir, "v3.0.0", [{"UPDATE_SIGNING_KEY", pem}, {"UPDATE_SIGNING_KEY_ID", "k7"}])

    assert text =~ "2 signed artifact(s)"

    manifest = out |> File.read!() |> Jason.decode!()
    assert manifest["tag"] == "v3.0.0"
    assert manifest["prerelease"] == false

    Process.put(:arb_update_keys, [{"k7", pub}])

    assert {:ok, %{tag: "v3.0.0", artifact: art}} =
             AppUpdate.plan(manifest, {:linux, "x86_64"}, "2.0.0")

    assert :ok = AppUpdate.verify_download(art, tarball)
    assert {:error, :bad_checksum, _} = AppUpdate.verify_download(art, tarball <> "x")

    assert {:ok, %{artifact: %{platform: "darwin-arm64"}}} =
             AppUpdate.plan(manifest, {:darwin, "arm64"}, "2.0.0")

    # …and another key does not.
    other = :crypto.generate_key(:eddsa, :ed25519) |> elem(0)
    Process.put(:arb_update_keys, [{"k7", other}])
    assert {:error, :bad_signature, _} = AppUpdate.plan(manifest, {:linux, "x86_64"}, "2.0.0")
  end

  test "without the secret the release still publishes: warning, no manifest, exit 0",
       %{dir: dir} do
    File.write!(Path.join(dir, "arbiter-v3.0.0-linux.tar.gz"), "x")
    {text, code, out} = run_script(dir, "v3.0.0", [{"UPDATE_SIGNING_KEY", ""}])
    assert code == 0
    assert text =~ "::warning"
    assert text =~ "UPDATE_SIGNING_KEY is not set"
    refute File.exists?(out)
  end

  test "a prerelease tag is never signed, and is not a failure", %{dir: dir, pem: pem} do
    File.write!(Path.join(dir, "arbiter-v3.0.0-rc1-linux.tar.gz"), "x")
    {text, code, out} = run_script(dir, "v3.0.0-rc1", [{"UPDATE_SIGNING_KEY", pem}])
    assert code == 0
    assert text =~ "not a plain vX.Y.Z tag"
    refute File.exists?(out)
  end

  test "an openssl without pkeyutl -rawin fails with a message naming the requirement",
       %{dir: dir, pem: pem} do
    fake = Path.join(dir, "fake-openssl")
    File.write!(fake, "#!/bin/sh\necho 'pkeyutl: Option unknown option -rawin' >&2\nexit 1\n")
    File.chmod!(fake, 0o755)
    File.write!(Path.join(dir, "arbiter-v3.0.0-linux.tar.gz"), "x")

    # PATH's only openssl is the fake; the Homebrew fallbacks are
    # pointed at a nonexistent path via OPENSSL_FALLBACKS so a host Homebrew openssl (macOS) is not picked up.
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.cp!(fake, Path.join(bin, "openssl"))

    {text, code, out} =
      run_script(dir, "v3.0.0", [
        {"UPDATE_SIGNING_KEY", pem},
        {"OPENSSL", fake},
        # Not "": System.cmd UNSETS a variable whose value is "", so the script would
        # fall back to its default Homebrew list. A path that does not exist disables it.
        {"OPENSSL_FALLBACKS", Path.join(dir, "no-openssl")},
        {"PATH", "#{bin}:/usr/bin:/bin"}
      ])

    assert code == 1
    assert text =~ "-rawin"
    refute File.exists?(out)
  end

  test "a malformed key fails loudly instead of publishing something unsigned", %{dir: dir} do
    File.write!(Path.join(dir, "arbiter-v3.0.0-linux.tar.gz"), "x")
    {text, code, _} = run_script(dir, "v3.0.0", [{"UPDATE_SIGNING_KEY", "not a key"}])
    assert code == 1
    assert text =~ "not a valid PEM private key"
  end
end
