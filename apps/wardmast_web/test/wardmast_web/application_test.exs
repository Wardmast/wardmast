defmodule WardmastWeb.ApplicationTest do
  use ExUnit.Case, async: true

  alias Wardmast.MCP.{OperatorProof, OperatorSocket}

  describe "operator_socket_children/1 (bd-8381tk)" do
    test "a serving endpoint gets the operator socket, keyed by its HTTP port" do
      assert [{OperatorSocket, opts}] =
               WardmastWeb.Application.operator_socket_children(serve?: true, port: 4848)

      assert opts[:path] == OperatorProof.socket_path(4848)
    end

    test "no socket when the endpoint does not serve (tests, `mix run`)" do
      assert [] = WardmastWeb.Application.operator_socket_children(serve?: false, port: 4848)
    end

    test "the operator can switch it off" do
      assert [] =
               WardmastWeb.Application.operator_socket_children(
                 serve?: true,
                 port: 4848,
                 enabled?: false
               )
    end
  end

  describe "fips_endpoint_https/2" do
    test "restricts endpoint :https thousand_island transport_options when fips is active" do
      cfg = [
        http: [port: 4848],
        https: [
          port: 4443,
          certfile: "/tmp/cert.pem",
          keyfile: "/tmp/key.pem",
          cipher_suite: :strong
        ]
      ]

      updated = WardmastWeb.Application.apply_fips_https(cfg, true)
      transport = updated[:https][:thousand_island_options][:transport_options]
      assert transport[:versions] == [:"tlsv1.3", :"tlsv1.2"]
      refute Enum.any?(transport[:ciphers], &(&1.cipher == :chacha20_poly1305))
    end

    test "leaves endpoint config unchanged when fips is inactive or :https is absent" do
      cfg = [http: [port: 4848]]
      assert WardmastWeb.Application.apply_fips_https(cfg, true) == cfg

      https_cfg = [http: [port: 4848], https: [port: 4443]]
      assert WardmastWeb.Application.apply_fips_https(https_cfg, false) == https_cfg
    end
  end
end
