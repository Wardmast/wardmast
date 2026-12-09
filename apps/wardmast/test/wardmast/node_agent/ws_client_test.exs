defmodule Wardmast.NodeAgent.WsClientTest do
  use ExUnit.Case, async: true

  alias Wardmast.NodeAgent.WsClient

  test "build_transport_opts restricts TLS suites for :https when fips: true" do
    opts =
      WsClient.build_transport_opts(:https,
        fips: true,
        connect_timeout_ms: 4_000,
        transport_opts: [verify: :verify_peer]
      )

    assert opts[:nodelay] == true
    assert opts[:timeout] == 4_000
    assert opts[:verify] == :verify_peer
    assert opts[:versions] == [:"tlsv1.3", :"tlsv1.2"]
    refute Enum.any?(opts[:ciphers], &(&1.cipher == :chacha20_poly1305))
  end

  test "build_transport_opts leaves :http or fips: false untouched" do
    http_opts = WsClient.build_transport_opts(:http, fips: true)
    refute Keyword.has_key?(http_opts, :ciphers)
    refute Keyword.has_key?(http_opts, :versions)

    non_fips_opts = WsClient.build_transport_opts(:https, fips: false)
    refute Keyword.has_key?(non_fips_opts, :ciphers)
  end
end
