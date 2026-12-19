defmodule Archeto.Worker.ContainerSpawnRepoImageTest do
  @moduledoc """
  KH11 (bd-cexq4j): the dispatch-time image preflight hands the publisher the repo
  it is building for (so the image lands in `<registry>/<repo>/worker`), and plans
  with the repo's configured `image.source`.
  """

  use ExUnit.Case, async: true

  alias Archeto.Test.FakeOciRegistry
  alias Archeto.Worker.CliSetFixture
  alias Archeto.Worker.ContainerSpawn
  alias Archeto.Worker.Image
  alias Archeto.Worker.Image.Publisher
  alias Archeto.Worker.Image.Registry

  @digest String.duplicate("a", 64)
  @containerfile "FROM docker.io/library/alpine:3\nRUN echo from-repo\n"

  @moduletag :tmp_dir

  defp git!(dir, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false"] ++
          args,
        stderr_to_stdout: true
      )

    out
  end

  defp repo!(tmp, files) do
    dir = Path.join(tmp, "repo")
    File.mkdir_p!(dir)
    git!(dir, ["init", "-q", "-b", "main"])

    for {path, body} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), body)
    end

    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-q", "-m", "init"])
    dir
  end

  defp registry_node, do: %{id: "n1", caps: %{"image" => "registry"}}

  defp opts(workspace, repo) do
    test = self()

    [
      workspace: workspace,
      repo: repo,
      plan: [
        resolver: fn ref ->
          send(test, {:resolved, ref})
          {:ok, "sha256:" <> @digest}
        end,
        arb_otp: "27.0"
      ],
      publish: [
        stub: fn ctx ->
          send(test, {:published, ctx})
          {:ok, %{ref: "registry.example.com/x/worker@sha256:" <> @digest}}
        end
      ]
    ]
  end

  defp ws(worker), do: %Archeto.Tasks.Workspace{config: %{"worker" => worker}}

  test "the publish context names the repo", %{tmp_dir: tmp} do
    repo_path = repo!(tmp, %{"README.md" => "hi\n"})

    assert :ok = ContainerSpawn.preflight_image(repo_path, registry_node(), opts(nil, "vstim"))
    assert_received {:published, %{repo: "vstim", repo_path: ^repo_path}}
  end

  test "the repo's image.source decides what is planned", %{tmp_dir: tmp} do
    repo_path = repo!(tmp, %{".arbiter/Containerfile" => @containerfile})
    workspace = ws(%{"repos" => %{"vstim" => %{"image" => %{"source" => "generated"}}}})

    assert :ok =
             ContainerSpawn.preflight_image(repo_path, registry_node(), opts(workspace, "vstim"))

    assert_received {:published, _}
    refute_received {:resolved, "docker.io/library/alpine:3"}

    assert :ok =
             ContainerSpawn.preflight_image(repo_path, registry_node(), opts(workspace, "other"))

    assert_received {:published, _}
    assert_received {:resolved, "docker.io/library/alpine:3"}
  end

  test "a source the repo cannot satisfy is image_unavailable, nothing published", %{tmp_dir: tmp} do
    repo_path = repo!(tmp, %{"README.md" => "hi\n"})
    workspace = ws(%{"repos" => %{"vstim" => %{"image" => %{"source" => "containerfile"}}}})

    assert {:error, {:image_unavailable, {:source_unavailable, :containerfile, _}}} =
             ContainerSpawn.preflight_image(repo_path, registry_node(), opts(workspace, "vstim"))

    refute_received {:published, _}
  end

  # bd-yprynn: a pod-mode server has no skopeo or podman; a repo's own image is refused at
  # planning with a typed error, before any pin lookup or `skopeo inspect` (exit 127).
  describe "pod mode (no builder)" do
    defp pod_opts(workspace, repo) do
      test = self()
      base = opts(workspace, repo)

      runner = fn cmd, _args, _opts ->
        send(test, {:ran, cmd})
        {"#{cmd}: not found", 127}
      end

      Keyword.update!(base, :plan, &(&1 ++ [pod_mode: true, runner: runner]))
    end

    test "a committed .arbiter/Containerfile is refused as a repo's own image", %{tmp_dir: tmp} do
      repo_path = repo!(tmp, %{".arbiter/Containerfile" => @containerfile})

      assert {:error, {:image_unavailable, {:pod_mode_no_builder, %{repo_custom?: true}}}} =
               ContainerSpawn.preflight_image(repo_path, registry_node(), pod_opts(nil, "vstim"))

      refute_received {:resolved, _}
      refute_received {:ran, _}
      refute_received {:published, _}
    end

    test "a prebuilt image is refused without running skopeo or podman", %{tmp_dir: tmp} do
      repo_path = repo!(tmp, %{"README.md" => "hi\n"})

      workspace =
        ws(%{
          "repos" => %{
            "vstim" => %{
              "image" => %{"source" => "prebuilt", "ref" => "registry.example.com/ci:1"}
            }
          }
        })

      assert {:error, {:image_unavailable, {:pod_mode_no_builder, %{repo_custom?: true}}}} =
               ContainerSpawn.preflight_image(
                 repo_path,
                 registry_node(),
                 pod_opts(workspace, "vstim")
               )

      refute_received {:ran, _}
      refute_received {:published, _}
    end

    # bd-iy285l: no stub here. The real publisher composes the image (`Image.Composer`)
    # against a fake public "GHCR" holding the release base and a fake private
    # nodes.registry, and the run is handed that image by digest.
    test "a generated plan's run image is composed, pushed to nodes.registry and taken " <>
           "by digest, with no container tool and no base pin",
         %{tmp_dir: tmp} do
      agent = start_supervised!(FakeOciRegistry)
      FakeOciRegistry.add(agent, "ghcr.test", auth: :bearer, anonymous_pull: true, cdn: true)
      FakeOciRegistry.add(agent, "registry.test", auth: :bearer, users: %{"bot" => "pw-0123"})

      FakeOciRegistry.put_image(agent, "ghcr.test", "archeto/archeto-worker-base",
        tags: ["0.6.72"]
      )

      server = start_supervised!({Publisher, name: nil, boot: false})
      req = [plug: FakeOciRegistry.plug(agent)]
      repo_path = repo!(tmp, %{"README.md" => "hi\n"})
      test = self()

      publish =
        [
          server: server,
          pod_mode: true,
          version: "0.6.72",
          config: %{registry: "registry.test/arbiter", username: "bot", password: "pw-0123"},
          worker_repository: "ghcr.test/archeto/archeto-worker-base",
          req_options: req,
          anonymous_probe: &Registry.anonymous_read(&1, &2, req_options: req),
          scratch: Path.join(tmp, "scratch"),
          runner: fn cmd, _args, _opts ->
            send(test, {:ran, cmd})
            {"#{cmd}: not found", 127}
          end
        ] ++ CliSetFixture.put(tmp)

      opts =
        nil
        |> pod_opts("vstim")
        |> Keyword.update!(:plan, &(&1 ++ [version: "0.6.72"]))
        |> Keyword.put(:publish, publish)

      assert :ok = ContainerSpawn.preflight_image(repo_path, registry_node(), opts)

      assert [%{kind: :worker, ref: ref}] = Publisher.published(server: server)
      assert ref =~ ~r"\Aregistry\.test/arbiter/vstim/worker@sha256:[0-9a-f]{64}\z"
      [_, digest] = String.split(ref, "@")
      assert FakeOciRegistry.manifest(agent, "registry.test", "arbiter/vstim/worker", digest)

      # The spawn's own call takes the same image, by digest, with no build plan left.
      {:ok, plan} = Image.plan(repo_path, "main", Keyword.fetch!(opts, :plan))
      ctx = %{repo: "vstim", workspace: nil, repo_path: repo_path, base: "main", seed_paths: nil}

      assert {:ok, %{ref: ^ref, plan: nil}} =
               ContainerSpawn.registry_image(
                 %{tag: plan.tag, plan: plan},
                 registry_node(),
                 ctx,
                 opts
               )

      refute_received {:ran, _}
      refute_received {:resolved, _}
    end
  end

  # SI11 (§21.5): the image's labels, not the host, say which providers can run.
  describe "provider_not_in_image preflight (SI11)" do
    defp with_providers(opts, providers) do
      Keyword.put(opts, :publish,
        stub: fn _ctx ->
          {:ok, %{ref: "registry.example.com/x/worker@sha256:" <> @digest, providers: providers}}
        end
      )
    end

    test "refuses a provider the published image does not list", %{tmp_dir: tmp} do
      repo_path = repo!(tmp, %{"README.md" => "hi\n"})
      opts = opts(nil, "vstim") |> with_providers(["claude"]) |> Keyword.put(:provider, "codex")

      assert {:error, {:image_unavailable, {:provider_not_in_image, "codex", ["claude"]}}} =
               ContainerSpawn.preflight_image(repo_path, registry_node(), opts)
    end

    test "passes a provider the image lists, and a run that names none", %{tmp_dir: tmp} do
      repo_path = repo!(tmp, %{"README.md" => "hi\n"})
      base = opts(nil, "vstim") |> with_providers(["claude", "codex"])

      assert :ok =
               ContainerSpawn.preflight_image(
                 repo_path,
                 registry_node(),
                 Keyword.put(base, :provider, :codex)
               )

      assert :ok = ContainerSpawn.preflight_image(repo_path, registry_node(), base)
    end
  end

  test "a node that cannot take the published image is refused: there is no plan to build", %{
    tmp_dir: tmp
  } do
    repo_path = repo!(tmp, %{"README.md" => "hi\n"})
    build_node = %{id: "n2", caps: %{"image" => "build"}}

    assert {:error, {:image_unavailable, :node_cannot_pull}} =
             ContainerSpawn.preflight_image(repo_path, build_node, opts(nil, "vstim"))

    refute_received {:published, _}
  end

  # bd-5fpj59 meets SI4: Dispatch's image gate publishes without waiting for the board's
  # promotion. For a machine that pulls, a publish still running is `image_pending` (the
  # card is held and woken when it settles), exactly as for a cluster.
  test "a pulling machine whose image is still publishing is image_pending", %{tmp_dir: tmp} do
    repo_path = repo!(tmp, %{"README.md" => "hi\n"})
    test = self()

    machine = %{
      id: "n3",
      name: "oryx",
      kind: :machine,
      workspace_ids: [],
      caps: %{"image" => "registry", "image_sources" => ["registry"]}
    }

    install = %{
      registry: "registry.example.com/arbiter",
      pull_username: "reader",
      pull_password: "pull-only"
    }

    nowait = [
      stub: fn ctx ->
        send(test, {:published, ctx})
        {:pending, :image_key_1}
      end,
      wait: false,
      on_done: fn _key, _result -> :ok end
    ]

    pulling = [image_source: [config: install, workspaces: []]]
    opts = Keyword.put(opts(nil, "vstim"), :publish, nowait) ++ pulling

    assert {:error, {:image_pending, :image_key_1}} =
             ContainerSpawn.preflight_image(repo_path, machine, opts)

    assert_received {:published, %{repo: "vstim"}}
  end

  describe "source: prebuilt (KH14)" do
    @ci_digest "sha256:" <> String.duplicate("c", 64)

    defp prebuilt_ws do
      ws(%{
        "repos" => %{
          "vstim" => %{
            "image" => %{
              "source" => "prebuilt",
              "ref" => "registry.example.com/ci/app:main",
              "registry" => "registry.example.com/arbiter"
            }
          }
        }
      })
    end

    # A fake skopeo whose image claims `revision` as its build commit.
    defp prebuilt_opts(revision) do
      test = self()

      runner = fn "skopeo", args, _ ->
        send(test, {:skopeo, args})

        labels = %{
          "arbiter.runtime-contract" => "1",
          "org.opencontainers.image.revision" => revision
        }

        {Jason.encode!(%{"Digest" => @ci_digest, "Labels" => labels}), 0}
      end

      opts(prebuilt_ws(), "vstim")
      |> Keyword.update!(:plan, &(&1 ++ [runner: runner, cache_ttl_ms: 0]))
    end

    test "plans the CI image, trusted by digest, and publishes the overlay", %{tmp_dir: tmp} do
      repo_path = repo!(tmp, %{"README.md" => "hi\n"})
      tip = git!(repo_path, ["rev-parse", "HEAD"]) |> String.trim()

      assert :ok = ContainerSpawn.preflight_image(repo_path, registry_node(), prebuilt_opts(tip))

      assert_received {:skopeo, ["inspect" | _] = args}
      assert "docker://registry.example.com/ci/app:main" in args
      assert_received {:published, %{repo: "vstim", repo_path: ^repo_path}}
    end

    test "an image built from an unmerged commit is image_unavailable, nothing published", %{
      tmp_dir: tmp
    } do
      repo_path = repo!(tmp, %{"README.md" => "hi\n"})
      git!(repo_path, ["checkout", "-q", "-b", "feature"])
      File.write!(Path.join(repo_path, "f.txt"), "f\n")
      git!(repo_path, ["add", "-A"])
      git!(repo_path, ["commit", "-q", "-m", "feature work"])
      unmerged = git!(repo_path, ["rev-parse", "HEAD"]) |> String.trim()
      git!(repo_path, ["checkout", "-q", "main"])

      assert {:error, {:image_unavailable, {:prebuilt_not_on_default, %{revision: ^unmerged}}}} =
               ContainerSpawn.preflight_image(
                 repo_path,
                 registry_node(),
                 prebuilt_opts(unmerged)
               )

      refute_received {:published, _}
    end

    # SI4 (docs/design/remote-workers.md §21.5): a prebuilt repo runs on any node that runs
    # the published image, machines that pull it included.
    test "a machine node that pulls the published image can run a prebuilt repo", %{tmp_dir: tmp} do
      repo_path = repo!(tmp, %{"README.md" => "hi\n"})
      tip = git!(repo_path, ["rev-parse", "HEAD"]) |> String.trim()

      machine = %{
        id: "n3",
        name: "oryx",
        kind: :machine,
        workspace_ids: [],
        caps: %{"image" => "registry", "image_sources" => ["registry"]}
      }

      install = %{
        registry: "registry.example.com/arbiter",
        pull_username: "reader",
        pull_password: "pull-only"
      }

      pulling = [image_source: [config: install, workspaces: []]]

      assert :ok =
               ContainerSpawn.preflight_image(repo_path, machine, prebuilt_opts(tip) ++ pulling)

      assert_received {:published, %{repo: "vstim"}}
    end

    test "a node that builds its own image cannot run a prebuilt repo", %{tmp_dir: tmp} do
      repo_path = repo!(tmp, %{"README.md" => "hi\n"})
      build_node = %{id: "n2", caps: %{"image" => "build"}}

      assert {:error, {:image_unavailable, :node_cannot_pull}} =
               ContainerSpawn.preflight_image(repo_path, build_node, prebuilt_opts("x"))

      refute_received {:skopeo, _}
      refute_received {:published, _}
    end
  end
end
