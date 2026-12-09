defmodule Wardmast.Forge.TrustTest do
  use ExUnit.Case, async: false

  alias Wardmast.Forge.Trust
  alias Wardmast.Providers.Github, as: Provider
  alias Wardmast.Mergers.Gitlab.Endpoint
  alias Wardmast.Worker.SpawnEnv

  @ca "/etc/ssl/internal-ca.pem"

  setup do
    prev = Application.get_env(:wardmast, :forge_ca_bundle)
    on_exit(fn -> restore(prev) end)
    :ok
  end

  defp restore(nil), do: Application.delete_env(:wardmast, :forge_ca_bundle)
  defp restore(v), do: Application.put_env(:wardmast, :forge_ca_bundle, v)

  test "unset: nothing changes" do
    Application.delete_env(:wardmast, :forge_ca_bundle)
    assert Trust.ca_bundle() == nil
    assert Trust.connect_options() == []
    assert Trust.worker_env() == []
    assert Trust.readonly_paths() == []
  end

  test "configured: client options, worker env, git config" do
    Application.put_env(:wardmast, :forge_ca_bundle, @ca)
    assert Trust.connect_options() == [transport_opts: [cacertfile: @ca]]
    env = Map.new(Trust.worker_env())

    for k <-
          ~w(SSL_CERT_FILE NODE_EXTRA_CA_CERTS GIT_SSL_CAINFO CURL_CA_BUNDLE REQUESTS_CA_BUNDLE) do
      assert env[k] == @ca
    end

    assert Trust.readonly_paths() == [@ca]
  end

  test "GitHub provider client and gitlab endpoint trust it; a per-config CA wins" do
    Application.put_env(:wardmast, :forge_ca_bundle, @ca)
    cfg = %{base_url: "https://ghe.corp/api/v3", token: "t", pool: nil}
    client = Provider.client(cfg, Wardmast.Mergers.Github.Error, stub_name: :x)
    assert client.connect_options == [transport_opts: [cacertfile: @ca]]

    assert Endpoint.connect_options(%{host: "gl.corp"}) == [transport_opts: [cacertfile: @ca]]

    assert Endpoint.connect_options(%{ca_cacertfile: "/own.pem"}) ==
             [transport_opts: [cacertfile: "/own.pem"]]
  end

  test "SpawnEnv.port_env carries the CA vars" do
    Application.put_env(:wardmast, :forge_ca_bundle, @ca)
    env = SpawnEnv.port_env([], "claude")
    assert {"GIT_SSL_CAINFO", @ca} in env
    assert {"SSL_CERT_FILE", @ca} in env
  end

  test "link_for follows the configured GitHub host, never github.com" do
    cfg = %{base_url: "https://ghe.corp/api/v3"}
    assert Trust.web_base(cfg) == "https://ghe.corp"
    assert Trust.web_base(%{base_url: "https://api.github.com"}) == "https://github.com"
  end
end
