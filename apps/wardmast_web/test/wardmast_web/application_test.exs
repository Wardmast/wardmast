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

  describe "FIPS PBKDF2 signing salts" do
    test "session_signing_salt returns >= 16 bytes when FIPS is active and keeps standard salt otherwise" do
      fips_salt = WardmastWeb.Endpoint.session_signing_salt(true)
      assert is_binary(fips_salt)
      assert byte_size(fips_salt) >= 16

      assert WardmastWeb.Endpoint.session_signing_salt(false) == "RokS/WOw"
    end

    test "apply_fips_live_view upgrades short salts to >= 16 bytes when FIPS is active" do
      cfg = [http: [port: 4848], live_view: [signing_salt: "0ekr3cZr"]]
      assert WardmastWeb.Application.apply_fips_live_view(cfg, false) == cfg

      updated = WardmastWeb.Application.apply_fips_live_view(cfg, true)
      salt = updated[:live_view][:signing_salt]
      assert is_binary(salt)
      assert byte_size(salt) >= 16

      custom = [live_view: [signing_salt: "custom-16-byte-salt"]]
      assert WardmastWeb.Application.apply_fips_live_view(custom, true) == custom
    end
  end
end
