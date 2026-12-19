defmodule Archeto.Doctor.PodModeTest do
  use ExUnit.Case, async: false

  alias Archeto.Doctor.PodMode, as: Doctor
  alias Archeto.PodMode

  setup do
    prior = Application.get_env(:archeto, PodMode)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:archeto, PodMode, prior),
        else: Application.delete_env(:archeto, PodMode)
    end)

    :ok
  end

  defp check(report, id), do: Enum.find(report.checks, &(&1.id == id))

  test "outside pod mode the report is empty: nothing to say" do
    Application.put_env(:archeto, PodMode, enabled: false)
    assert %{enabled: false, checks: []} = Doctor.report(capture_status: fn -> :ok end)
  end

  describe "in pod mode" do
    setup do
      Application.put_env(:archeto, PodMode, enabled: true, env: %{})
      :ok
    end

    test "screenshots: ok when the capture sandbox works" do
      report = Doctor.report(capture_status: fn -> :ok end)
      assert %{enabled: true} = report
      assert %{status: "ok"} = check(report, "screenshots")
    end

    test "screenshots: a sandbox the pod cannot provide is reported with the reason and a fix" do
      report =
        Doctor.report(capture_status: fn -> {:error, {:tool_not_found, "bwrap", nil}} end)

      assert %{status: "warn", detail: detail, hint: hint} = check(report, "screenshots")
      assert detail =~ "bubblewrap (bwrap) is not installed"
      assert detail =~ "refused"
      assert hint =~ "user namespaces"
    end

    test "screenshots: a probe that raises is reported, not propagated" do
      report = Doctor.report(capture_status: fn -> raise "boom" end)
      assert %{status: "warn", detail: detail} = check(report, "screenshots")
      assert detail =~ "boom"
    end

    test "pty_sessions: always a warning that coordinator PTY sessions are unsupported" do
      report = Doctor.report(capture_status: fn -> :ok end)
      assert %{status: "warn", detail: detail} = check(report, "pty_sessions")
      assert detail =~ "unsupported"
    end

    test "install_id: ok when configured, a warning when it falls back to the volume" do
      Application.put_env(:archeto, PodMode,
        enabled: true,
        env: %{"WARDMAST_INSTALL_ID" => "abcdefghij0123456789"}
      )

      assert %{status: "ok"} = check(Doctor.report(capture_status: fn -> :ok end), "install_id")

      Application.put_env(:archeto, PodMode, enabled: true, env: %{})

      assert %{status: "warn", hint: hint} =
               check(Doctor.report(capture_status: fn -> :ok end), "install_id")

      assert hint =~ "WARDMAST_INSTALL_ID"
    end

    test "install_id: a malformed one fails" do
      Application.put_env(:archeto, PodMode,
        enabled: true,
        env: %{"WARDMAST_INSTALL_ID" => "BAD"}
      )

      assert %{status: "fail"} = check(Doctor.report(capture_status: fn -> :ok end), "install_id")
    end
  end

  describe "image publishing (bd-yprynn)" do
    @controller "ghcr.io/archeto/archeto-controller@sha256:" <> String.duplicate("a", 64)
    @worker "ghcr.io/archeto/archeto-worker-base@sha256:" <> String.duplicate("b", 64)

    setup do
      Application.put_env(:archeto, PodMode, enabled: true, env: %{})
      :ok
    end

    defp images(facts), do: Doctor.report(capture_status: fn -> :ok end, images: fn -> facts end)

    test "ok: names both release images by digest, and where run images are composed to" do
      facts = %{
        registry: "registry.example.test/arbiter",
        published: [%{kind: :controller, ref: @controller}, %{kind: :worker_base, ref: @worker}],
        last_error: nil
      }

      assert %{status: "ok", detail: detail} = check(images(facts), "images")
      assert detail =~ @controller
      assert detail =~ @worker
      assert detail =~ "run image: composed"
      assert detail =~ "pushed to registry.example.test/arbiter"
      assert detail =~ "repo's own Containerfile or prebuilt image is not built in pod mode"
    end

    test "ok: names the last composed run image (bd-iy285l)" do
      run = "registry.example.test/arbiter/vstim/worker@sha256:" <> String.duplicate("c", 64)

      facts = %{
        registry: "registry.example.test/arbiter",
        published: [
          %{kind: :worker, ref: run},
          %{kind: :controller, ref: @controller},
          %{kind: :worker_base, ref: @worker}
        ],
        last_error: nil
      }

      assert %{status: "ok", detail: detail} = check(images(facts), "images")
      assert detail =~ "run image: last composed " <> run
    end

    test "fail: a failed compose is shown against the run image (bd-iy285l)" do
      facts = %{
        registry: "registry.example.test/arbiter",
        published: [%{kind: :controller, ref: @controller}, %{kind: :worker_base, ref: @worker}],
        last_error: "worker: {:registry_denied, \"registry.example.test/arbiter/x/worker\", 401}",
        errors: %{
          worker: "worker: {:registry_denied, \"registry.example.test/arbiter/x/worker\", 401}"
        }
      }

      assert %{status: "fail", detail: detail, hint: hint} = check(images(facts), "images")
      assert detail =~ "run image: the last compose failed (worker: {:registry_denied"
      assert detail =~ "worker base: " <> @worker
      assert hint =~ "nodes.registry"
    end

    test "fail: lists what exists, what is missing and why" do
      facts = %{
        registry: "registry.example.test/arbiter",
        published: [%{kind: :controller, ref: @controller}],
        last_error: "worker_base: {:error, {:image_not_published, \"ghcr.io/x:1\"}}"
      }

      assert %{status: "fail", detail: detail, hint: hint} = check(images(facts), "images")
      assert detail =~ @controller
      assert detail =~ "worker base: missing"
      assert detail =~ "image_not_published"
      assert hint =~ "released"
    end

    test "fail: a per-image error is shown against the image it belongs to" do
      facts = %{
        registry: "registry.example.test/arbiter",
        published: [%{kind: :worker_base, ref: @worker}],
        last_error: "worker_base: stale",
        errors: %{controller: "controller: {:registry_unreachable, \"ghcr.io\", :nxdomain}"}
      }

      assert %{status: "fail", detail: detail} = check(images(facts), "images")
      assert detail =~ "controller (and canary): missing (controller: {:registry_unreachable"
      assert detail =~ "worker base: " <> @worker
    end

    test "fail: nothing resolved yet says the boot task has not finished or failed" do
      facts = %{registry: "registry.example.test/arbiter", published: [], last_error: nil}

      assert %{status: "fail", detail: detail} = check(images(facts), "images")
      assert detail =~ "controller (and canary): missing"
      assert detail =~ "worker base: missing"
    end

    test "fail: no nodes.registry means a node has no prefix to pull under" do
      facts = %{registry: nil, published: [], last_error: nil}
      assert %{status: "fail", hint: hint} = check(images(facts), "images")
      assert hint =~ "nodes.registry"
    end

    test "fail: no nodes.registry says cluster runs hold, typed (bd-iy285l)" do
      facts = %{
        registry: nil,
        published: [%{kind: :controller, ref: @controller}, %{kind: :worker_base, ref: @worker}],
        last_error: nil
      }

      assert %{status: "fail", detail: detail} = check(images(facts), "images")
      assert detail =~ "run image: not composed"
      assert detail =~ "{:pod_mode_no_builder, %{needs: :registry}}"
    end
  end

  describe "pod checks (K8S-7)" do
    setup do
      Application.put_env(:archeto, PodMode, enabled: true, env: %{})
      dir = Path.join(System.tmp_dir!(), "arb-pod-doctor-#{System.unique_integer([:positive])}")
      data = Path.join(dir, "data")
      cache = Path.join(dir, "cache")
      File.mkdir_p!(data)
      File.mkdir_p!(cache)
      on_exit(fn -> File.rm_rf(dir) end)

      # Everything healthy; a test overrides the one it is about.
      opts = [
        capture_status: fn -> :ok end,
        readyz: fn -> :ok end,
        paths: [{"data", data}, {"cache", cache}],
        object_store: fn -> :ok end,
        leader: fn -> {:held, 7} end
      ]

      {:ok, opts: opts, data: data, cache: cache, dir: dir}
    end

    test "all four pod checks are ok on a healthy pod", %{opts: opts} do
      report = Doctor.report(opts)

      for id <- ~w(readyz volumes object_store leader_lease) do
        assert %{status: "ok"} = check(report, id), "#{id} should be ok"
      end
    end

    test "readyz: ok when the probe answers", %{opts: opts} do
      assert %{status: "ok", detail: detail} = check(Doctor.report(opts), "readyz")
      assert detail =~ "/readyz"
    end

    test "readyz: fails with the reason when it does not answer", %{opts: opts} do
      opts = Keyword.put(opts, :readyz, fn -> {:error, "HTTP 503 not_leader"} end)
      assert %{status: "fail", detail: detail, hint: hint} = check(Doctor.report(opts), "readyz")
      assert detail =~ "HTTP 503 not_leader"
      assert hint =~ "probe"
    end

    test "readyz: a probe that raises is a fail, not a crash", %{opts: opts} do
      opts = Keyword.put(opts, :readyz, fn -> raise "boom" end)
      assert %{status: "fail", detail: detail} = check(Doctor.report(opts), "readyz")
      assert detail =~ "boom"
    end

    test "volumes: ok when the data and cache paths are writable, leaving no probe file behind",
         %{opts: opts, data: data, cache: cache} do
      assert %{status: "ok", detail: detail} = check(Doctor.report(opts), "volumes")
      assert detail =~ data
      assert detail =~ cache
      assert File.ls!(data) == []
      assert File.ls!(cache) == []
    end

    test "volumes: fails naming the path that cannot be written", %{opts: opts, dir: dir} do
      missing = Path.join(dir, "not-mounted")

      opts =
        Keyword.put(opts, :paths, [
          {"data", Keyword.fetch!(opts, :paths) |> hd() |> elem(1)},
          {"cache", missing}
        ])

      assert %{status: "fail", detail: detail, hint: hint} = check(Doctor.report(opts), "volumes")
      assert detail =~ "cache"
      assert detail =~ missing
      assert hint =~ "volume"
    end

    test "object_store: ok when the bucket answers", %{opts: opts} do
      assert %{status: "ok"} = check(Doctor.report(opts), "object_store")
    end

    test "object_store: fails with the reason when the bucket is unreachable", %{opts: opts} do
      opts = Keyword.put(opts, :object_store, fn -> {:error, "cannot reach the endpoint"} end)

      assert %{status: "fail", detail: detail, hint: hint} =
               check(Doctor.report(opts), "object_store")

      assert detail =~ "cannot reach the endpoint"
      assert hint =~ "objectStore"
    end

    test "leader_lease: ok when this pod holds it", %{opts: opts} do
      assert %{status: "ok", detail: detail} = check(Doctor.report(opts), "leader_lease")
      assert detail =~ "fencing token 7"
    end

    test "leader_lease: ok, saying so, when no lease is in use (SQLite: the volume is the fence)",
         %{opts: opts} do
      opts = Keyword.put(opts, :leader, fn -> :no_lease end)
      assert %{status: "ok", detail: detail} = check(Doctor.report(opts), "leader_lease")
      assert detail =~ "no lease"
    end

    test "the default probes: the local object store answers a HEAD, and no lease runs on SQLite",
         %{opts: opts} do
      opts = Keyword.drop(opts, [:object_store, :leader])
      report = Doctor.report(opts)
      assert %{status: "ok"} = check(report, "object_store")
      assert %{status: "ok", detail: detail} = check(report, "leader_lease")
      assert detail =~ "no lease"
    end

    test "leader_lease: fails when another pod holds it", %{opts: opts} do
      opts = Keyword.put(opts, :leader, fn -> {:error, :not_leader} end)

      assert %{status: "fail", detail: detail, hint: hint} =
               check(Doctor.report(opts), "leader_lease")

      assert detail =~ "does not hold"
      assert hint =~ "one replica"
    end
  end
end
