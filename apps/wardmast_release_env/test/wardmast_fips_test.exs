defmodule Wardmast.FipsTest do
  use ExUnit.Case, async: true

  alias Wardmast.Fips

  describe "env_enabled?/1" do
    test "recognizes truthy and falsy WARDMAST_FIPS values" do
      for truthy <- ["1", "true", "TRUE", "True"] do
        assert Fips.env_enabled?(%{"WARDMAST_FIPS" => truthy})
      end

      for falsy <- [nil, "", "0", "false", "FALSE", "False"] do
        env = if is_nil(falsy), do: %{}, else: %{"WARDMAST_FIPS" => falsy}
        refute Fips.env_enabled?(env)
      end
    end

    test "supports legacy ARB_FIPS / ARBITER_FIPS via Wardmast.Env precedence" do
      assert Fips.env_enabled?(%{"ARB_FIPS" => "1"})
      refute Fips.env_enabled?(%{"WARDMAST_FIPS" => "0", "ARB_FIPS" => "1"})
    end

    test "raises on unrecognized WARDMAST_FIPS value" do
      assert_raise RuntimeError, ~r/WARDMAST_FIPS must be/, fn ->
        Fips.env_enabled?(%{"WARDMAST_FIPS" => "maybe"})
      end
    end
  end

  describe "enforce!/1" do
    test "is a no-op when WARDMAST_FIPS is not requested" do
      assert :ok =
               Fips.enforce!(
                 env: %{},
                 info_fips_fun: fn -> flunk("should not inspect crypto when unset") end
               )
    end

    test "succeeds when crypto:info_fips/0 is already :enabled and provider is available" do
      assert :ok =
               Fips.enforce!(
                 env: %{"WARDMAST_FIPS" => "1"},
                 info_fips_fun: fn -> :enabled end,
                 info_fun: fn ->
                   %{fips_provider_available: true, fips_provider_buildinfo: ~c"3.5.9"}
                 end
               )
    end

    test "tries enable_fips_mode(true) when :not_enabled and succeeds once enabled" do
      {:ok, agent} = Agent.start_link(fn -> :not_enabled end)

      assert :ok =
               Fips.enforce!(
                 env: %{"WARDMAST_FIPS" => "1"},
                 info_fips_fun: fn -> Agent.get(agent, & &1) end,
                 enable_fips_fun: fn true ->
                   Agent.update(agent, fn _ -> :enabled end)
                   true
                 end,
                 info_fun: fn -> %{fips_provider_available: true} end
               )
    end

    test "fails fast with a clear error when OTP crypto has no FIPS support (:not_supported)" do
      assert_raise RuntimeError, ~r/WARDMAST_FIPS=1.*not_supported/, fn ->
        Fips.enforce!(
          env: %{"WARDMAST_FIPS" => "1"},
          info_fips_fun: fn -> :not_supported end,
          info_fun: fn -> %{fips_provider_available: false} end
        )
      end
    end

    test "fails fast with a clear error when FIPS cannot be enabled at runtime" do
      assert_raise RuntimeError, ~r/WARDMAST_FIPS=1.*could not be enabled/, fn ->
        Fips.enforce!(
          env: %{"WARDMAST_FIPS" => "1"},
          info_fips_fun: fn -> :not_enabled end,
          enable_fips_fun: fn true -> false end,
          info_fun: fn -> %{fips_provider_available: false} end
        )
      end
    end

    test "fails if enabled but fips_provider_available is false" do
      assert_raise RuntimeError, ~r/FIPS provider is not available/, fn ->
        Fips.enforce!(
          env: %{"WARDMAST_FIPS" => "1"},
          info_fips_fun: fn -> :enabled end,
          info_fun: fn -> %{fips_provider_available: false} end
        )
      end
    end
  end

  describe "status/1" do
    test "reports live crypto status and formats charlist buildinfo/cryptolib" do
      status =
        Fips.status(
          env: %{"WARDMAST_FIPS" => "1"},
          info_fips_fun: fn -> :enabled end,
          info_fun: fn ->
            %{
              fips_provider_available: true,
              fips_provider_buildinfo: ~c"3.5.9",
              cryptolib_version_linked: ~c"OpenSSL 3.5.9 29 Sep 2026"
            }
          end
        )

      assert status == %{
               fips_mode: "enabled",
               fips_enabled: true,
               fips_capable: true,
               fips_provider_available: true,
               provider_version: "3.5.9",
               cryptolib: "OpenSSL 3.5.9 29 Sep 2026",
               env_requested: true
             }
    end

    test "reports real OTP crypto status on this host" do
      status = Fips.status()
      assert status.fips_mode in ["enabled", "not_enabled", "not_supported"]
      assert is_boolean(status.fips_enabled)
      assert is_boolean(status.fips_provider_available)
      assert is_binary(status.cryptolib)
    end
  end

  describe "FIPS TLS options" do
    test "client options restrict versions, ciphers, curves, and signature algorithms" do
      opts = Fips.tls_client_options()

      assert opts[:versions] == [:"tlsv1.3", :"tlsv1.2"]
      assert opts[:eccs] == [:secp384r1, :secp256r1, :secp521r1]
      assert opts[:supported_groups] == [:secp384r1, :secp256r1, :secp521r1]

      ciphers = opts[:ciphers]
      assert ciphers != []
      assert Enum.all?(ciphers, &(&1.cipher in [:aes_256_gcm, :aes_128_gcm]))
      assert Enum.all?(ciphers, &(&1.key_exchange in [:any, :ecdhe_ecdsa, :ecdhe_rsa, :dhe_rsa]))
      refute Enum.any?(ciphers, &(&1.cipher == :chacha20_poly1305))

      sigalgs = opts[:signature_algs]
      assert sigalgs != []
      refute Enum.any?(sigalgs, &(to_string(&1) =~ "brainpool" or to_string(&1) =~ "eddsa"))
    end

    test "tls12_only omits supported_groups and uses TLS 1.2 signature algs" do
      opts = Fips.tls_server_options(tls12_only: true)

      assert opts[:versions] == [:"tlsv1.2"]
      refute Keyword.has_key?(opts, :supported_groups)
      assert opts[:honor_cipher_order] == true
      assert {:ok, sock} = :ssl.listen(0, [{:verify, :verify_none} | opts])
      :ssl.close(sock)
    end

    test "TLS 1.3 + 1.2 server options are accepted by :ssl.listen/2" do
      opts = Fips.tls_server_options()
      assert {:ok, sock} = :ssl.listen(0, [{:verify, :verify_none} | opts])
      :ssl.close(sock)
    end

    test "merge_tls_client_options preserves caller transport opts while enforcing FIPS suites" do
      merged =
        Fips.merge_tls_client_options(
          verify: :verify_peer,
          cacertfile: ~c"/etc/ssl/certs/ca.pem",
          ciphers: [%{cipher: :chacha20_poly1305}],
          versions: [:"tlsv1.3", :"tlsv1.2", :"tlsv1.1"]
        )

      assert merged[:verify] == :verify_peer
      assert merged[:cacertfile] == ~c"/etc/ssl/certs/ca.pem"
      assert merged[:versions] == [:"tlsv1.3", :"tlsv1.2"]
      refute Enum.any?(merged[:ciphers], &(&1.cipher == :chacha20_poly1305))
    end

    test "merge_tls_client_options rejects legacy-only TLS versions" do
      assert_raise RuntimeError, ~r/no FIPS-approved TLS versions/, fn ->
        Fips.merge_tls_client_options(versions: [:tlsv1, :"tlsv1.1"])
      end
    end

    test "merge_bandit_https_options restricts thousand_island transport_options" do
      https =
        Fips.merge_bandit_https_options(
          port: 4443,
          certfile: "/tmp/cert.pem",
          keyfile: "/tmp/key.pem",
          cipher_suite: :compatible
        )

      transport = https[:thousand_island_options][:transport_options]
      assert transport[:versions] == [:"tlsv1.3", :"tlsv1.2"]
      assert transport[:honor_cipher_order] == true
      refute Enum.any?(transport[:ciphers], &(&1.cipher == :chacha20_poly1305))
    end

    test "finch_pools returns default pool TLS config when fips: true, empty map when fips: false" do
      assert %{} == Fips.finch_pools(fips: false)

      pools = Fips.finch_pools(fips: true)
      transport = pools[:default][:conn_opts][:transport_opts]
      assert transport[:versions] == [:"tlsv1.3", :"tlsv1.2"]
      refute Enum.any?(transport[:ciphers], &(&1.cipher == :chacha20_poly1305))
    end

    test "req_fips_connect_options updates HTTPS requests without plug stub when fips is enabled" do
      uri = URI.parse("https://api.github.com/user")

      assert {:update, connect_opts} =
               Fips.req_fips_connect_options(
                 uri,
                 %{connect_options: [timeout: 5_000]},
                 %{fips_enabled_override: true}
               )

      assert connect_opts[:timeout] == 5_000
      assert connect_opts[:transport_opts][:versions] == [:"tlsv1.3", :"tlsv1.2"]

      assert :unchanged ==
               Fips.req_fips_connect_options(
                 URI.parse("http://127.0.0.1:4848/api/version"),
                 %{},
                 %{fips_enabled_override: true}
               )

      assert :unchanged ==
               Fips.req_fips_connect_options(
                 uri,
                 %{plug: {Req.Test, :stub}},
                 %{fips_enabled_override: true}
               )

      assert :unchanged ==
               Fips.req_fips_connect_options(uri, %{}, %{fips_enabled_override: false})
    end
  end
end
