defmodule Wardmast.NodeAgent.PodChannel.CertLegacyCATest do
  @moduledoc """
  Cross-version compatibility of the pod-channel certificates (bd-5py0ey).

  v0.6.55 changed the key identifier from SHA-1 to truncated SHA-256 and also
  *recomputed* every leaf's AuthorityKeyIdentifier from the persisted CA's key,
  so under an install CA minted by an older release the AKID no longer equalled
  the CA's SubjectKeyIdentifier. OpenSSL (curl in the pod seed) builds chains by
  matching AKID to SKID and failed with "unable to get local issuer certificate";
  Erlang's `:public_key.pkix_path_validation/3` never checks that linkage, so
  every other test passed.

  `pkix_path_validation/3` DOES pass for the mismatched chain (the existing
  cert tests passed against the broken code), so these tests compare AKID and
  SKI directly and also run `openssl verify`.

  The "legacy" CA here is minted by the `openssl` CLI with
  `subjectKeyIdentifier = hash`, i.e. a SHA-1 SKI, exactly what the persisted
  `wardmast-ca` ConfigMap holds.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Wardmast.NodeAgent.PodChannel.Cert

  setup %{tmp_dir: dir} do
    openssl = System.find_executable("openssl") || flunk("openssl is required for this test")

    key_path = Path.join(dir, "ca.key")
    cert_path = Path.join(dir, "ca.pem")
    conf_path = Path.join(dir, "ca.cnf")

    File.write!(conf_path, """
    [req]
    distinguished_name = dn
    prompt = no
    x509_extensions = ext
    [dn]
    O = arbiter
    CN = arbiter-install-ca
    [ext]
    basicConstraints = critical, CA:TRUE, pathlen:0
    keyUsage = critical, keyCertSign, cRLSign
    subjectKeyIdentifier = hash
    """)

    run!(openssl, ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key_path])

    run!(openssl, [
      "req",
      "-new",
      "-x509",
      "-key",
      key_path,
      "-out",
      cert_path,
      "-days",
      "3650",
      "-config",
      conf_path,
      "-sha256"
    ])

    {:ok, ca} = Cert.load_ca(File.read!(cert_path), File.read!(key_path))
    nb = DateTime.add(DateTime.utc_now(), -60)
    na = DateTime.add(DateTime.utc_now(), 86_400)
    %{openssl: openssl, ca: ca, ca_path: cert_path, nb: nb, na: na, dir: dir}
  end

  test "the fixture CA really has a SHA-1 SKI (20 bytes of SHA-1 over the key)", %{ca: ca} do
    {:ECPrivateKey, _, _, _, point, _} = ca.key
    assert ski(ca.der) == :crypto.hash(:sha, point)
  end

  test "server cert under a SHA-1-SKI CA carries AKID == the CA's stored SKI", ctx do
    server = Cert.server(ctx.ca, ["wardmast-controller"], [{10, 0, 0, 1}], ctx.nb, ctx.na)
    assert akid(server.der) == ski(ctx.ca.der)
  end

  test "leaf under a SHA-1-SKI CA carries AKID == the CA's stored SKI", ctx do
    leaf = Cert.leaf(ctx.ca, "run-0123456789ab", "proxy", ctx.nb, ctx.na)
    assert akid(leaf.der) == ski(ctx.ca.der)
  end

  test "openssl verifies a server cert and a leaf issued under a SHA-1-SKI CA", ctx do
    server = Cert.server(ctx.ca, ["wardmast-controller"], [{10, 0, 0, 1}], ctx.nb, ctx.na)
    leaf = Cert.leaf(ctx.ca, "run-0123456789ab", "proxy", ctx.nb, ctx.na)

    for {name, cert, purpose} <- [{"server", server, "sslserver"}, {"leaf", leaf, "sslclient"}] do
      path = Path.join(ctx.dir, "#{name}.pem")
      File.write!(path, Cert.pem_cert(cert.der))

      {out, status} =
        System.cmd(
          ctx.openssl,
          ["verify", "-x509_strict", "-purpose", purpose, "-CAfile", ctx.ca_path, path],
          stderr_to_stdout: true
        )

      assert status == 0, "openssl verify #{name} failed: #{out}"
    end
  end

  test "a freshly minted CA signs leaves whose AKID equals its SKI", ctx do
    ca = Cert.ca(ctx.nb, ctx.na)
    assert akid(ca.der) == ski(ca.der)
    leaf = Cert.leaf(ca, "run-x", "proxy", ctx.nb, ctx.na)
    assert akid(leaf.der) == ski(ca.der)
    assert byte_size(ski(ca.der)) == 20
  end

  defp run!(openssl, args) do
    {out, status} = System.cmd(openssl, args, stderr_to_stdout: true)
    if status != 0, do: flunk("openssl #{Enum.join(args, " ")} failed: #{out}")
    out
  end

  defp ext_value(der, oid) do
    {:OTPCertificate, tbs, _, _} = :public_key.pkix_decode_cert(der, :otp)
    exts = elem(tbs, 10)
    {:Extension, ^oid, _, value} = List.keyfind(exts, oid, 1)
    value
  end

  defp ski(der), do: ext_value(der, {2, 5, 29, 14})
  defp akid(der), do: der |> ext_value({2, 5, 29, 35}) |> elem(1)
end
