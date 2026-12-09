defmodule Wardmast.NodeAgent.PodChannel.TlsTest do
  @moduledoc "The `:ssl` server options both pod-channel listeners share."
  use ExUnit.Case, async: true

  alias Wardmast.NodeAgent.PodChannel.Cert
  alias Wardmast.NodeAgent.PodChannel.Tls

  setup do
    nb = DateTime.add(DateTime.utc_now(), -60)
    na = DateTime.add(DateTime.utc_now(), 86_400)
    ca = Cert.ca(nb, na)
    %{ca: ca, identity: Cert.leaf(ca, "controller", "server", nb, na)}
  end

  test "session tickets are disabled", %{ca: ca, identity: id} do
    assert Tls.server_options(id, ca)[:session_tickets] == :disabled
  end

  test "TLS 1.3 with 1.2 fallback by default", %{ca: ca, identity: id} do
    assert Tls.server_options(id, ca)[:versions] == [:"tlsv1.3", :"tlsv1.2"]
  end

  test "tls12_only pins the listener to TLS 1.2", %{ca: ca, identity: id} do
    assert Tls.server_options(id, ca, tls12_only: true)[:versions] == [:"tlsv1.2"]
  end

  test "fips: true restricts ciphers, curves, and signature algorithms", %{ca: ca, identity: id} do
    opts = Tls.server_options(id, ca, fips: true)

    assert opts[:versions] == [:"tlsv1.3", :"tlsv1.2"]
    assert opts[:eccs] == [:secp384r1, :secp256r1, :secp521r1]
    assert opts[:supported_groups] == [:secp384r1, :secp256r1, :secp521r1]
    assert Enum.all?(opts[:ciphers], &(&1.cipher in [:aes_256_gcm, :aes_128_gcm]))
    refute Enum.any?(opts[:ciphers], &(&1.cipher == :chacha20_poly1305))

    opts12 = Tls.server_options(id, ca, fips: true, tls12_only: true)
    assert opts12[:versions] == [:"tlsv1.2"]
    refute Keyword.has_key?(opts12, :supported_groups)
  end
end
