defmodule Wardmast.Forge.TrustTest do
  use ExUnit.Case, async: false

  alias Wardmast.Forge.Trust
  alias Wardmast.Mergers.Gitlab.Endpoint
  alias Wardmast.Providers.Github, as: Provider
  alias Wardmast.Worker.SpawnEnv

  @pem "-----BEGIN CERTIFICATE-----\nTUFSS0VSLUlOVEVSTkFMLUNB\n-----END CERTIFICATE-----\n"

  setup do
    prev = Application.get_env(:wardmast, :forge_ca_bundle)
    prev_combined = Application.get_env(:wardmast, :forge_ca_combined_path)

    dir = Path.join(System.tmp_dir!(), "trust_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    ca = Path.join(dir, "internal-ca.pem")
    combined = Path.join(dir, "combined.pem")
    File.write!(ca, @pem)
    Application.put_env(:wardmast, :forge_ca_combined_path, combined)

    on_exit(fn ->
      restore(:forge_ca_bundle, prev)
      restore(:forge_ca_combined_path, prev_combined)
      File.rm_rf!(dir)
    end)

    {:ok, ca: ca, combined: combined}
  end

  defp restore(key, nil), do: Application.delete_env(:wardmast, key)
  defp restore(key, v), do: Application.put_env(:wardmast, key, v)

  test "unset: nothing changes" do
    Application.delete_env(:wardmast, :forge_ca_bundle)
    assert Trust.ca_bundle() == nil
    assert Trust.connect_options() == []
    assert Trust.worker_env() == []
    assert Trust.readonly_paths() == []
  end

  test "combined bundle holds the system roots and the configured cert", %{
    ca: ca,
    combined: combined
  } do
    Application.put_env(:wardmast, :forge_ca_bundle, ca)
    assert Trust.effective_bundle() == combined
    entries = :public_key.pem_decode(File.read!(combined))
    assert Enum.any?(entries, &match?({:Certificate, "MARKER-INTERNAL-CA", _}, &1))
    [{:cert, sys_der, _} | _] = :public_key.cacerts_get()
    assert Enum.any?(entries, &match?({:Certificate, ^sys_der, _}, &1))
  end

  test "configured: client options, worker env, mounts", %{ca: ca, combined: combined} do
    Application.put_env(:wardmast, :forge_ca_bundle, ca)
    assert Trust.connect_options() == [transport_opts: [cacertfile: combined]]
    env = Map.new(Trust.worker_env())

    for k <- ~w(SSL_CERT_FILE GIT_SSL_CAINFO CURL_CA_BUNDLE REQUESTS_CA_BUNDLE) do
      assert env[k] == combined
    end

    assert env["NODE_EXTRA_CA_CERTS"] == ca
    assert Enum.sort(Trust.readonly_paths()) == Enum.sort([ca, combined])
  end

  test "GitHub provider client and gitlab endpoint trust it; a per-config CA wins", %{
    ca: ca,
    combined: combined
  } do
    Application.put_env(:wardmast, :forge_ca_bundle, ca)
    cfg = %{base_url: "https://ghe.corp/api/v3", token: "t", pool: nil}
    client = Provider.client(cfg, Wardmast.Mergers.Github.Error, stub_name: :x)
    assert client.connect_options == [transport_opts: [cacertfile: combined]]

    assert Endpoint.connect_options(%{host: "gl.corp"}) ==
             [transport_opts: [cacertfile: combined]]

    assert Endpoint.connect_options(%{ca_cacertfile: "/own.pem"}) ==
             [transport_opts: [cacertfile: "/own.pem"]]
  end

  test "SpawnEnv.port_env carries the CA vars", %{ca: ca, combined: combined} do
    Application.put_env(:wardmast, :forge_ca_bundle, ca)
    env = SpawnEnv.port_env([], "claude")
    assert {"GIT_SSL_CAINFO", combined} in env
    assert {"SSL_CERT_FILE", combined} in env
    assert {"NODE_EXTRA_CA_CERTS", ca} in env
  end

  test "link_for follows the configured GitHub host, never github.com" do
    cfg = %{base_url: "https://ghe.corp/api/v3"}
    assert Trust.web_base(cfg) == "https://ghe.corp"
    assert Trust.web_base(%{base_url: "https://api.github.com"}) == "https://github.com"
  end

  test "remote_bundle ships both PEMs and maps primary paths into the config dir", %{ca: ca} do
    Application.put_env(:wardmast, :forge_ca_bundle, ca)
    eff = Trust.effective_bundle()

    assert %{files: files, paths: paths} = Trust.remote_bundle("/cfg")
    assert files["forge-ca-configured.pem"] == @pem
    assert is_binary(files["forge-ca-bundle.pem"])
    assert paths[ca] == "/cfg/forge-ca-configured.pem"
    assert paths[eff] == "/cfg/forge-ca-bundle.pem"

    Application.delete_env(:wardmast, :forge_ca_bundle)
    assert Trust.remote_bundle("/cfg") == %{files: %{}, paths: %{}}
  end
end
