defmodule WardmastCli.FipsReqPluginTest do
  use ExUnit.Case, async: false

  alias WardmastCli.FipsReqPlugin

  test "enforces FIPS TLS options on https requests when fips is enabled" do
    req =
      Req.new(
        base_url: "https://api.github.com",
        url: "/user",
        plugins: [FipsReqPlugin],
        connect_options: [timeout: 5_000, transport_opts: [cacertfile: ~c"/etc/ssl/ca.pem"]]
      )
      |> Req.Request.put_private(:fips_enabled_override, true)

    updated_req = run_request_steps_only(req)

    connect_opts = updated_req.options[:connect_options]
    assert connect_opts[:timeout] == 5_000

    transport = connect_opts[:transport_opts]
    assert transport[:cacertfile] == ~c"/etc/ssl/ca.pem"
    assert transport[:versions] == [:"tlsv1.3", :"tlsv1.2"]
    refute Enum.any?(transport[:ciphers], &(&1.cipher == :chacha20_poly1305))
  end

  test "leaves http requests and Req.Test stubs untouched" do
    http_req =
      Req.new(base_url: "http://127.0.0.1:4848", url: "/api/version", plugins: [FipsReqPlugin])
      |> Req.Request.put_private(:fips_enabled_override, true)

    assert run_request_steps_only(http_req).options[:connect_options] == nil

    stub_req =
      Req.new(
        url: "https://api.github.com/user",
        plug: {Req.Test, :stub},
        plugins: [FipsReqPlugin]
      )
      |> Req.Request.put_private(:fips_enabled_override, true)

    assert run_request_steps_only(stub_req).options[:connect_options] == nil
  end

  test "configure_req_fips!/0 registers FipsReqPlugin in Req.default_options/1 idempotently" do
    prev = Req.default_options()

    on_exit(fn ->
      Req.default_options(prev)
    end)

    Req.default_options([])
    assert :ok = WardmastCli.Main.configure_req_fips!()
    assert FipsReqPlugin in Keyword.get(Req.default_options(), :plugins, [])

    # Idempotent on repeated calls.
    assert :ok = WardmastCli.Main.configure_req_fips!()

    assert Enum.count(Keyword.get(Req.default_options(), :plugins, []), &(&1 == FipsReqPlugin)) ==
             1
  end

  defp run_request_steps_only(req) do
    Enum.reduce(req.request_steps, req, fn {_name, step}, acc ->
      step.(acc)
    end)
  end
end
