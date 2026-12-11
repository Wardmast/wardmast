defmodule WardmastCli.Cmd.SelfUpdateBoundaryTest do
  use WardmastCli.CliCase, async: false

  alias WardmastCli.Cmd.SelfUpdate

  @repo "acme/arbiter"

  setup do
    tmp = Path.join(System.tmp_dir!(), "ward-su-bnd-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    install_path = Path.join(tmp, "ward")

    System.put_env("WARDMAST_INSTALL_BIN", install_path)
    System.put_env("ARB_RELEASE_REPO", @repo)
    System.put_env("WARDMAST_BOUNDARY_MODE", "true")
    System.delete_env("ARB_GITHUB_API")
    System.delete_env("WARDMAST_GITHUB_API")

    on_exit(fn ->
      System.delete_env("WARDMAST_INSTALL_BIN")
      System.delete_env("ARB_RELEASE_REPO")
      System.delete_env("WARDMAST_BOUNDARY_MODE")
      System.delete_env("ARB_GITHUB_API")
      System.delete_env("WARDMAST_GITHUB_API")
      File.rm_rf(tmp)
    end)

    {:ok, install_path: install_path}
  end

  test "refuses self-update from public GitHub in boundary mode" do
    parent = self()

    stub_routes([
      {{"get", "/repos/#{@repo}/releases/latest"},
       fn conn ->
         send(parent, {:network_called, conn.host})
         Req.Test.json(conn, %{"tag_name" => "v9.9.9", "assets" => []})
       end}
    ])

    {_out, err, code} = capture(fn -> SelfUpdate.run([]) end)
    assert code == 1
    assert err =~ "boundary mode"
    refute_receive {:network_called, _}
  end

  test "allows self-update from an internal GitHub API mirror in boundary mode", %{
    install_path: install_path
  } do
    System.put_env("WARDMAST_GITHUB_API", "https://github.internal/api/v3")
    bin = "#!/bin/sh\necho new\n"
    sha = :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)

    stub_routes([
      {{"get", "/api/v3/repos/#{@repo}/releases/latest"},
       {%{
          "tag_name" => "v9.9.9",
          "assets" => [
            %{
              "name" => "ward",
              "browser_download_url" => "https://github.internal/dl/v9.9.9/ward"
            },
            %{
              "name" => "ward.sha256",
              "browser_download_url" => "https://github.internal/dl/v9.9.9/ward.sha256"
            }
          ]
        }, 200}},
      {{"get", "/dl/v9.9.9/ward"},
       fn conn ->
         conn
         |> Plug.Conn.put_resp_content_type("application/octet-stream")
         |> Plug.Conn.send_resp(200, bin)
       end},
      {{"get", "/dl/v9.9.9/ward.sha256"},
       fn conn ->
         conn
         |> Plug.Conn.put_resp_content_type("text/plain")
         |> Plug.Conn.send_resp(200, "#{sha}  ward\n")
       end}
    ])

    {_out, err, code} = capture(fn -> SelfUpdate.run(["--json"]) end)
    assert code == 0, err
    assert File.read!(install_path) == bin
  end
end
