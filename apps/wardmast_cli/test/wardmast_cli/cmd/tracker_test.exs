defmodule WardmastCli.Cmd.TrackerTest do
  use WardmastCli.CliCase, async: true

  alias WardmastCli.Cmd.Tracker

  @moduletag :tmp_dir

  defp capture_body(path, response, status \\ 200) do
    test_pid = self()

    stub_routes([
      {{"post", path},
       fn conn ->
         {:ok, raw, conn} = Plug.Conn.read_body(conn)
         send(test_pid, {:body, Jason.decode!(raw)})
         conn |> Plug.Conn.put_status(status) |> Req.Test.json(response)
       end}
    ])
  end

  @plan %{
    "mode" => "dry_run",
    "candidates" => [
      %{
        "old_tracker_ref" => "1409",
        "title" => "Epic: clinics",
        "local_epic_id" => "emr-1",
        "proposed_action" => "migrate",
        "child_tasks" => [%{}, %{}],
        "target_state" => "open"
      }
    ],
    "skipped" => []
  }

  test "default is a dry-run plan request and says nothing was written" do
    capture_body("/api/tracker/migrate_epics", @plan)

    {out, _err, 0} = capture(fn -> Tracker.run(["migrate-epics"]) end)

    assert_received {:body, %{"mode" => "plan"}}
    assert out =~ "1409"
    assert out =~ "2 child stories"
    assert out =~ "nothing was written"
  end

  test "--apply requests apply and writes the manifest it gets back", %{tmp_dir: dir} do
    path = Path.join(dir, "m.json")

    manifest = %{
      "mode" => "apply",
      "entries" => [%{"status" => "applied", "old_tracker_ref" => "1409"}]
    }

    capture_body("/api/tracker/migrate_epics", manifest)

    {_out, _err, 0} =
      capture(fn ->
        Tracker.run([
          "migrate-epics",
          "--apply",
          "--manifest",
          path,
          "--old-story",
          "close",
          "--ref",
          "1409"
        ])
      end)

    assert_received {:body, %{"mode" => "apply", "old_story" => "close", "ref" => "1409"}}
    assert path |> File.read!() |> Jason.decode!() == manifest
  end

  test "--rollback posts the manifest file and rewrites it", %{tmp_dir: dir} do
    path = Path.join(dir, "m.json")
    File.write!(path, Jason.encode!(%{"entries" => [%{"status" => "applied"}]}))
    result = %{"mode" => "rollback", "entries" => [%{"status" => "rolled_back"}]}
    capture_body("/api/tracker/migrate_epics", result)

    {_out, _err, 0} = capture(fn -> Tracker.run(["migrate-epics", "--rollback", path]) end)

    assert_received {:body, %{"mode" => "rollback", "manifest" => %{"entries" => [_]}}}
    assert path |> File.read!() |> Jason.decode!() == result
  end

  test "a partial apply still writes the manifest but exits 1", %{tmp_dir: dir} do
    path = Path.join(dir, "m.json")
    manifest = %{"mode" => "apply", "entries" => [%{"status" => "failed", "error" => "boom"}]}
    capture_body("/api/tracker/migrate_epics", manifest, 207)

    {_out, err, code} =
      capture(fn -> Tracker.run(["migrate-epics", "--apply", "--manifest", path]) end)

    assert code == 1
    assert err =~ "FAILED"
    assert File.exists?(path)
  end

  test "rejects --apply with --rollback" do
    {_out, err, code} =
      capture(fn -> Tracker.run(["migrate-epics", "--apply", "--rollback", "x"]) end)

    assert code != 0
    assert err =~ "exclusive"
  end

  test "migrate-epics requests use a receive timeout well past the 10s default", %{tmp_dir: dir} do
    test_pid = self()

    adapter = fn request ->
      send(test_pid, {:receive_timeout, request.options[:receive_timeout]})
      {request, Req.Response.new(status: 200, body: @plan)}
    end

    Process.put(:bd2_req_options, adapter: adapter, retry: false)

    path = Path.join(dir, "m.json")

    {_out, _err, 0} =
      capture(fn -> Tracker.run(["migrate-epics", "--apply", "--manifest", path]) end)

    assert_received {:receive_timeout, apply_timeout}
    assert apply_timeout > 60_000

    {_out, _err, 0} = capture(fn -> Tracker.run(["migrate-epics"]) end)
    assert_received {:receive_timeout, plan_timeout}
    assert plan_timeout > 60_000
  end
end
