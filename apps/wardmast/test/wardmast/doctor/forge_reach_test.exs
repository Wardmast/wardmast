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

  test "configured_urls skips the public hosts" do
    assert ForgeReach.configured_urls() == []
  end
end
