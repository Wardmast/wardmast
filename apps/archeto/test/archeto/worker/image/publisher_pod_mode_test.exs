defmodule Archeto.Worker.Image.PublisherPodModeTest do
  @moduledoc """
  bd-yprynn: `Image.Publisher` in pod mode. The server image has no podman, skopeo or
  buildah, so the publisher must not reach for one: it names the release's controller
  and worker base images by digest (`Image.PodImages`), composes a run image over the
  registry API (`Image.Composer`, bd-iy285l) and answers a typed
  `{:pod_mode_no_builder, _}` for what still needs a builder (a repo's own image) or a
  registry, never `podman exited 127`.
  """

  use ExUnit.Case, async: true

  alias Archeto.Test.FakeOciRegistry
  alias Archeto.Worker.CliSetFixture
  alias Archeto.Worker.Image.Pins
  alias Archeto.Worker.Image.PodImages
  alias Archeto.Worker.Image.Publisher
  alias Archeto.Worker.Image.Registry

  @controller_digest "sha256:" <> String.duplicate("a", 64)
  @password "pw-NEVER-LOGGED-0123"
  @base_repo "archeto/archeto-worker-base"
  @worker_digest "sha256:" <> String.duplicate("b", 64)

  @moduletag :tmp_dir

  # What the server image really has for podman and skopeo: nothing. Any call is a test failure.
  defp missing_binary(test_pid) do
    fn cmd, args, _opts ->
      send(test_pid, {:ran, cmd, args})
      {"#{cmd}: not found", 127}
    end
  end

  defp registry(missing \\ []) do
    fn conn ->
      case {conn.method, conn.request_path} do
        {"HEAD", "/v2/archeto/archeto-controller/manifests/0.6.72"} ->
          answer(conn, :controller in missing, @controller_digest)

        {"HEAD", "/v2/archeto/archeto-worker-base/manifests/0.6.72"} ->
          answer(conn, :worker in missing, @worker_digest)

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end
  end

  defp answer(conn, true, _digest), do: Plug.Conn.send_resp(conn, 404, "")

  defp answer(conn, false, digest) do
    conn
    |> Plug.Conn.put_resp_header("docker-content-digest", digest)
    |> Plug.Conn.send_resp(200, "")
  end

  setup %{tmp_dir: tmp} do
    server = start_supervised!({Publisher, name: nil, boot: false})

    opts = [
      server: server,
      pod_mode: true,
      config: %{registry: "registry.test/arbiter", insecure?: false},
      runner: missing_binary(self()),
      scratch: Path.join(tmp, "scratch"),
      version: "0.6.72",
      controller_repository: "registry.test/archeto/archeto-controller",
      worker_repository: "registry.test/archeto/archeto-worker-base",
      req_options: [plug: registry()]
    ]

    plan = %{
      tag: "localhost/arbiter-dev/generated-x:abc123def456",
      name: "generated-x",
      hash: "abc123def456",
      containerfile: "FROM scratch",
      build_args: [],
      source: :generated,
      base: %{tag: "localhost/arbiter-dev/base:bbbbbbbbbbbb", hash: "bbbbbbbbbbbb"}
    }

    ctx = %{plan: plan, repo: "vstim", repo_path: "/repo", base: "main", seed_paths: nil}
    {:ok, opts: opts, ctx: ctx, server: server}
  end

  describe "publish_controller/1" do
    test "names the release controller image by digest and never runs a container tool",
         %{opts: opts} do
      assert {:ok, result} = Publisher.publish_controller(opts)
      assert result.ref == "registry.test/archeto/archeto-controller@" <> @controller_digest
      assert result.tag == "0.6.72"
      refute_received {:ran, _, _}
    end

    test "an unpublished release image is a typed error, not an exit code", %{opts: opts} do
      opts = Keyword.put(opts, :req_options, plug: registry([:controller]))

      assert {:error, {:image_not_published, "registry.test/archeto/archeto-controller:0.6.72"}} =
               Publisher.publish_controller(opts)

      refute_received {:ran, _, _}
    end
  end

  describe "publish_worker_base/1" do
    test "names the release worker base image by digest", %{opts: opts, server: server} do
      assert {:ok, result} = Publisher.publish_worker_base(opts)
      assert result.ref == "registry.test/archeto/archeto-worker-base@" <> @worker_digest
      assert [%{kind: :worker_base}] = Publisher.published(server: server)
      refute_received {:ran, _, _}
    end

    test "is :disabled outside pod mode: a primary with a builder builds its own",
         %{opts: opts} do
      assert Publisher.publish_worker_base(Keyword.put(opts, :pod_mode, false)) == :disabled
    end
  end

  describe "ensure_ready/2: the run image is composed, not built (bd-iy285l)" do
    setup %{opts: opts, tmp_dir: tmp} do
      agent = start_supervised!(FakeOciRegistry)
      FakeOciRegistry.add(agent, "ghcr.test", auth: :bearer, anonymous_pull: true, cdn: true)
      FakeOciRegistry.add(agent, "registry.test", auth: :bearer, users: %{"bot" => @password})
      base = FakeOciRegistry.put_image(agent, "ghcr.test", @base_repo, tags: ["0.6.72"])
      req = [plug: FakeOciRegistry.plug(agent)]

      opts =
        opts
        |> Keyword.merge(CliSetFixture.put(tmp))
        |> Keyword.merge(
          config: %{registry: "registry.test/arbiter", username: "bot", password: @password},
          worker_repository: "ghcr.test/" <> @base_repo,
          req_options: req,
          anonymous_probe: &Registry.anonymous_read(&1, &2, req_options: req)
        )

      {:ok, agent: agent, opts: opts, base: base}
    end

    test "a generated plan is composed on the release base and pushed to nodes.registry, " <>
           "by digest, with no container tool",
         %{opts: opts, ctx: ctx, agent: agent, base: base, server: server} do
      assert {:ok, result} = Publisher.ensure_ready(ctx, opts)

      assert result.ref =~ ~r"\Aregistry\.test/arbiter/vstim/worker@sha256:[0-9a-f]{64}\z"
      assert [%{layer: :toolchain, digest: base_digest}, %{layer: :cli}] = result.layers
      assert base_digest == base.digest
      assert "claude" in result.providers
      [_, digest] = String.split(result.ref, "@")

      assert {_type, manifest} =
               FakeOciRegistry.manifest(agent, "registry.test", "arbiter/vstim/worker", digest)

      assert FakeOciRegistry.digest(manifest) == digest
      assert [%{kind: :worker, ref: ref}] = Publisher.published(server: server)
      assert ref == result.ref
      refute_received {:ran, _, _}

      # Cached by the plan and the CLI set: the next dispatch asks the registry nothing.
      before = length(FakeOciRegistry.requests(agent, "registry.test"))
      assert {:ok, ^result} = Publisher.ensure_ready(ctx, opts)
      assert length(FakeOciRegistry.requests(agent, "registry.test")) == before
    end

    test "a public nodes.registry is refused before anything is pushed",
         %{opts: opts, ctx: ctx, agent: agent} do
      FakeOciRegistry.add(agent, "registry.test",
        auth: :bearer,
        users: %{"bot" => @password},
        anonymous_pull: true
      )

      assert {:error, {:public_registry, "registry.test/arbiter/vstim/worker"}} =
               Publisher.ensure_ready(ctx, opts)

      assert FakeOciRegistry.writes(agent, "registry.test") == []
    end

    # An open registry (registry:2 with no auth, k3d's default registry) answers an
    # anonymous client 404 for a repository nothing was pushed to yet; the first push
    # would make the CLIs readable by anyone, so it is refused like the second.
    test "an open nodes.registry is refused on the first push too, before anything is pushed",
         %{opts: opts, ctx: ctx, agent: agent} do
      FakeOciRegistry.add(agent, "registry.test", auth: :none)

      assert {:error, {:public_registry, "registry.test/arbiter/vstim/worker"}} =
               Publisher.ensure_ready(ctx, opts)

      assert FakeOciRegistry.writes(agent, "registry.test") == []
    end

    test "... unless it sets public_ok", %{opts: opts, ctx: ctx, agent: agent} do
      FakeOciRegistry.add(agent, "registry.test",
        auth: :bearer,
        users: %{"bot" => @password},
        anonymous_pull: true
      )

      opts = Keyword.update!(opts, :config, &Map.put(&1, :public_ok, true))

      assert {:ok, %{ref: "registry.test/arbiter/vstim/worker@" <> _}} =
               Publisher.ensure_ready(ctx, opts)
    end

    test "a failed compose is a typed error held against the run image",
         %{opts: opts, ctx: ctx, agent: agent, server: server} do
      FakeOciRegistry.fail(agent, "registry.test", {"PUT", :manifest}, {500, "boom"})

      assert {:error, {:push_failed, "registry.test/arbiter/vstim/worker:" <> _, 500, _}} =
               Publisher.ensure_ready(ctx, opts)

      assert %{worker: message} = Publisher.errors(server: server)
      assert message =~ "push_failed"
    end
  end

  describe "ensure_ready/2" do
    test "a repo's own Containerfile or prebuilt image is refused, and says so",
         %{opts: opts, ctx: ctx} do
      for source <- [:repo, :prebuilt] do
        ctx = put_in(ctx.plan.source, source)

        assert {:error, {:pod_mode_no_builder, %{repo_custom?: true} = detail}} =
                 Publisher.ensure_ready(ctx, opts)

        assert PodImages.describe_error({:pod_mode_no_builder, detail}) =~ "own image"
      end

      refute_received {:ran, _, _}
    end

    test "no registry: the composed image has nowhere to go, a typed hold (not :disabled)",
         %{opts: opts, ctx: ctx} do
      assert {:error, {:pod_mode_no_builder, %{needs: :registry, repo_custom?: false}}} =
               Publisher.ensure_ready(ctx, Keyword.put(opts, :config, %{registry: nil}))

      refute_received {:ran, _, _}
    end

    test "no registry and a repo's own image: the repo image is the reason", %{
      opts: opts,
      ctx: ctx
    } do
      ctx = put_in(ctx.plan.source, :repo)

      assert {:error, {:pod_mode_no_builder, %{repo_custom?: true}}} =
               Publisher.ensure_ready(ctx, Keyword.put(opts, :config, %{registry: nil}))
    end

    test "outside pod mode no registry is still :disabled", %{opts: opts, ctx: ctx} do
      opts = opts |> Keyword.put(:config, %{registry: nil}) |> Keyword.put(:pod_mode, false)
      assert Publisher.ensure_ready(ctx, opts) == :disabled
    end
  end

  describe "base image pins (Pins.resolve_remote/2)" do
    test "pod mode answers typed, not `podman exited 127`", %{opts: opts} do
      assert {:error, {:pod_mode_no_builder, %{needs: :base_pin}}} =
               Pins.resolve_remote("docker.io/library/debian:trixie-slim", opts)

      refute_received {:ran, _, _}
    end
  end

  describe "the boot task" do
    test "publishes the controller and the worker base without a container tool", %{opts: opts} do
      server =
        start_supervised!(
          {Publisher,
           name: nil, boot: true, boot_delay_ms: 0, boot_opts: Keyword.delete(opts, :server)},
          id: :boot
        )

      opts = Keyword.put(opts, :server, server)
      assert {:ok, _} = Publisher.publish_controller(opts)
      assert {:ok, _} = Publisher.publish_worker_base(opts)

      kinds = server |> then(&Publisher.published(server: &1)) |> Enum.map(& &1.kind)
      assert :controller in kinds and :worker_base in kinds
      refute_received {:ran, _, _}
    end

    test "a sibling image that publishes does not clear another image's failure", %{opts: opts} do
      opts =
        Keyword.put(opts, :req_options, plug: registry([:controller]))

      server =
        start_supervised!(
          {Publisher,
           name: nil, boot: true, boot_delay_ms: 0, boot_opts: Keyword.delete(opts, :server)},
          id: :boot_partial
        )

      opts = Keyword.put(opts, :server, server)
      assert {:error, {:image_not_published, _}} = Publisher.publish_controller(opts)
      assert {:ok, _} = Publisher.publish_worker_base(opts)

      kinds = server |> then(&Publisher.published(server: &1)) |> Enum.map(& &1.kind)
      assert kinds == [:worker_base]
      assert %{controller: error} = Publisher.errors(server: server)
      assert error =~ "image_not_published"
      assert Publisher.last_error(server: server) =~ "controller"
    end
  end
end
