defmodule Wardmast.Fips.ReqPluginTest do
  use ExUnit.Case, async: true

  alias Wardmast.Fips.ReqPlugin

  test "enforces FIPS TLS options on https requests when fips is enabled" do
    req =
      Req.new(
        base_url: "https://api.github.com",
        url: "/user",
        plugins: [ReqPlugin],
        connect_options: [timeout: 5_000, transport_opts: [cacertfile: ~c"/etc/ssl/ca.pem"]]
      )
      |> Req.Request.put_private(:fips_enabled_override, true)

    {updated_req, _steps} = run_request_steps_only(req)

    connect_opts = updated_req.options[:connect_options]
    assert connect_opts[:timeout] == 5_000

    transport = connect_opts[:transport_opts]
    assert transport[:cacertfile] == ~c"/etc/ssl/ca.pem"
    assert transport[:versions] == [:"tlsv1.3", :"tlsv1.2"]
    refute Enum.any?(transport[:ciphers], &(&1.cipher == :chacha20_poly1305))
  end

  test "leaves http requests untouched" do
    req =
      Req.new(base_url: "http://127.0.0.1:4848", url: "/api/version", plugins: [ReqPlugin])
      |> Req.Request.put_private(:fips_enabled_override, true)

    {updated_req, _} = run_request_steps_only(req)
    assert updated_req.options[:connect_options] == nil
  end

  test "leaves Req.Test stubbed requests untouched" do
    req =
      Req.new(url: "https://api.github.com/user", plug: {Req.Test, :stub}, plugins: [ReqPlugin])
      |> Req.Request.put_private(:fips_enabled_override, true)

    {updated_req, _} = run_request_steps_only(req)
    assert updated_req.options[:connect_options] == nil
  end

  @root Path.expand("../../../..", __DIR__)

  test "is a no-op when fips is disabled" do
    req =
      Req.new(url: "https://api.github.com/user", plugins: [ReqPlugin])
      |> Req.Request.put_private(:fips_enabled_override, false)

    {updated_req, _} = run_request_steps_only(req)
    assert updated_req.options[:connect_options] == nil
  end

  test "no production Req call site overrides global plugins: without a FIPS plugin" do
    lib_files =
      Path.wildcard(Path.join(@root, "apps/{wardmast,wardmast_web,wardmast_cli}/lib/**/*.ex"))

    offenders =
      for file <- lib_files,
          source = File.read!(file),
          source =~ ~r/\bplugins:\s*\[/,
          not (source =~ "Fips.ReqPlugin" or source =~ "FipsReqPlugin") do
        Path.relative_to(file, @root)
      end

    assert offenders == [],
           "Passing `plugins:` to Req replaces Req.default_options(:plugins) and skips FIPS TLS: #{inspect(offenders)}"
  end

  defp run_request_steps_only(req) do
    updated =
      Enum.reduce(req.request_steps, req, fn {_name, step}, acc ->
        step.(acc)
      end)

    {updated, updated.request_steps}
  end
end
