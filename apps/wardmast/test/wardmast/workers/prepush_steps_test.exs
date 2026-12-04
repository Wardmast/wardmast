defmodule Wardmast.Workers.PrepushStepsTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Workers.PrepushSteps

  defp result(name, status, extra \\ %{}) do
    Map.merge(
      %{
        name: name,
        cmd: "cmd #{name}",
        scope: :all,
        status: status,
        exit_status: if(status == :passed, do: 0, else: 1),
        duration_ms: 12,
        output: "",
        reason: nil
      },
      extra
    )
  end

  test "record/4 writes one row per step, list/1 returns them in recipe order across attempts" do
    run_id = Ash.UUID.generate()

    assert :ok =
             PrepushSteps.record(run_id, "bd-1", 1, [
               result("format", :failed, %{output: "needs formatting"}),
               result("compile", :passed),
               result("credo", :skipped, %{exit_status: nil, output: "skipped: nothing touched"})
             ])

    assert :ok = PrepushSteps.record(run_id, "bd-1", 2, [result("format", :passed)])

    rows = PrepushSteps.list(run_id)

    assert Enum.map(rows, &{&1.attempt, &1.name, &1.status}) == [
             {1, "format", :failed},
             {1, "compile", :passed},
             {1, "credo", :skipped},
             {2, "format", :passed}
           ]

    assert [%{output: "needs formatting", exit_status: 1, duration_ms: 12, cmd: "cmd format"} | _] =
             rows
  end

  test "output is bounded" do
    run_id = Ash.UUID.generate()

    PrepushSteps.record(run_id, "bd-1", 1, [
      result("big", :failed, %{output: String.duplicate("x", 50_000)})
    ])

    assert [%{output: out}] = PrepushSteps.list(run_id)
    assert byte_size(out) <= 8_100
  end

  test "a run with no id records nothing and does not raise" do
    assert :ok =
             PrepushSteps.record(nil, "bd-1", 1, [
               result("format", :passed, %{full_output: "full log"})
             ])

    assert PrepushSteps.list(nil) == []
  end

  test "to_map/1 is the JSON-ready shape" do
    run_id = Ash.UUID.generate()
    PrepushSteps.record(run_id, "bd-1", 1, [result("format", :timeout, %{exit_status: 124})])

    assert [
             %{
               name: "format",
               status: "timeout",
               attempt: 1,
               exit_status: 124,
               duration_ms: 12,
               cmd: "cmd format",
               scope: "all"
             } = map
           ] = run_id |> PrepushSteps.list() |> Enum.map(&PrepushSteps.to_map/1)

    assert Map.has_key?(map, :output)
  end

  describe "full step logs" do
    setup do
      root = Path.join(System.tmp_dir!(), "pc-logs-#{System.unique_integer([:positive])}")
      prev = Application.get_env(:wardmast, :output_log_root)
      Application.put_env(:wardmast, :output_log_root, root)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:wardmast, :output_log_root, prev),
          else: Application.delete_env(:wardmast, :output_log_root)

        File.rm_rf!(root)
      end)
    end

    test "record/4 saves each executed step's full, redacted output under the run id" do
      run_id = Ash.UUID.generate()
      big = String.duplicate("line\n", 20_000)

      PrepushSteps.record(run_id, "bd-1", 1, [
        result("tests", :failed, %{output: "digest", full_output: big}),
        result("format", :passed, %{full_output: "formatted ok\n"}),
        result("credo", :skipped, %{exit_status: nil, output: "skipped"})
      ])

      assert [tests, format, credo] =
               run_id |> PrepushSteps.list() |> Enum.map(&PrepushSteps.to_map/1)

      assert File.read!(tests.log_path) == big
      assert File.read!(format.log_path) == "formatted ok\n"
      assert credo.log_path == nil
      assert String.starts_with?(tests.log_path, Wardmast.Worker.OutputLog.root())
      assert tests.log_path =~ run_id
    end
  end

  describe "coverage/1 (bd-1yxerr)" do
    alias Wardmast.Workers.Run

    defp run!(node_id) do
      Ash.create!(Run, %{
        task_id: "bd-#{System.unique_integer([:positive])}",
        repo: "app",
        kind: :implement,
        provider: "claude",
        state: :finished,
        node_id: node_id,
        started_at: DateTime.utc_now()
      })
    end

    test "counts, per node, the runs whose checks ran and the runs where one could not be run" do
      node_a = Ash.UUID.generate()
      node_b = Ash.UUID.generate()

      unsupported =
        result("format", :error, %{
          exit_status: nil,
          output: "the check could not be run: {:error, :unsupported}"
        })

      infra = result("tests", :skipped, %{exit_status: nil, output: "skipped: infra (deps)"})

      # a cluster run whose every step could not be run
      a1 = run!(node_a)
      PrepushSteps.record(a1.id, a1.task_id, 1, [unsupported, unsupported])
      # a cluster run that was checked (one gate pass red, one green)
      a2 = run!(node_a)
      PrepushSteps.record(a2.id, a2.task_id, 1, [result("format", :failed)])
      PrepushSteps.record(a2.id, a2.task_id, 2, [result("format", :passed)])
      # a run on another node skipped for infra
      b1 = run!(node_b)
      PrepushSteps.record(b1.id, b1.task_id, 1, [infra])
      # a local run, checked
      l1 = run!(nil)
      PrepushSteps.record(l1.id, l1.task_id, 1, [result("format", :passed)])
      # a run that recorded no steps counts nowhere
      _none = run!(node_a)

      since = DateTime.add(DateTime.utc_now(), -3600)

      assert PrepushSteps.coverage(since) == %{
               node_a => %{runs: 2, unrun: 1},
               node_b => %{runs: 1, unrun: 1},
               nil => %{runs: 1, unrun: 0}
             }
    end

    test "steps recorded before `since` are not counted" do
      node = Ash.UUID.generate()
      r = run!(node)
      PrepushSteps.record(r.id, r.task_id, 1, [result("format", :error, %{exit_status: nil})])

      assert PrepushSteps.coverage(DateTime.add(DateTime.utc_now(), 3600)) == %{}
    end
  end
end
