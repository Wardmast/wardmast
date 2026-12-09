defmodule Wardmast.Doctor.ForgeReachTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Doctor.ForgeReach

  test "reports reachability per host using the Req plug" do
    plug = fn conn -> Plug.Conn.send_resp(conn, 200, "") end
    report = ForgeReach.report(["https://ghe.corp"], req_options: [plug: plug])
    assert [%{url: "https://ghe.corp", reachable: true, detail: "HTTP 200"}] = report.hosts
  end

  test "reports a transport failure as unreachable" do
    plug = fn conn -> Req.Test.transport_error(conn, :econnrefused) end
    report = ForgeReach.report(["https://ghe.corp"], req_options: [plug: plug])
    assert [%{reachable: false}] = report.hosts
  end

  test "flags a configured CA bundle that is missing on disk" do
    prev = Application.get_env(:wardmast, :forge_ca_bundle)
    Application.put_env(:wardmast, :forge_ca_bundle, "/nonexistent/ca.pem")

    on_exit(fn ->
      if prev,
        do: Application.put_env(:wardmast, :forge_ca_bundle, prev),
        else: Application.delete_env(:wardmast, :forge_ca_bundle)
    end)

    assert %{ca_present: false, ca_bundle: "/nonexistent/ca.pem"} = ForgeReach.report([], [])
  end

  test "configured_targets keeps self-hosted roots and per-config CA, skips public hosts" do
    ws = fn name, cfg ->
      {:ok, _} = Ash.create(Wardmast.Tasks.Workspace, %{name: name, prefix: name, config: cfg})
    end

    ws.("fr1", %{
      "tracker" => %{
        "strategy" => "github",
        "config" => %{"base_url" => "https://api.github.com"}
      },
      "merge" => %{
        "strategy" => "github",
        "config" => %{"base_url" => "https://ghe.corp/api/v3"}
      }
    })

    ws.("fr2", %{
      "tracker" => %{
        "strategy" => "gitlab",
        "config" => %{"host" => "gl.corp", "ca_cacertfile" => "/etc/gl-ca.pem"}
      }
    })

    ws.("fr3", %{
      "tracker" => %{"strategy" => "gitlab", "config" => %{"host" => "gitlab.com"}}
    })

    targets = ForgeReach.configured_targets()
    assert {"https://ghe.corp", nil} in targets
    assert {"https://gl.corp", "/etc/gl-ca.pem"} in targets
    refute Enum.any?(targets, fn {u, _} -> u =~ "github.com" or u =~ "gitlab.com" end)
  end
end
