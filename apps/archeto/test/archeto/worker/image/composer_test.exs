defmodule Archeto.Worker.Image.ComposerTest do
  @moduledoc """
  bd-iy285l: a pod-mode server has no podman, skopeo or buildah, so it composes the run
  image itself: the release `archeto-worker-base`, by digest, plus one layer holding the
  pinned provider CLIs and `arb`, pushed to the private `nodes.registry` over the
  registry HTTP API. Both registries are `FakeOciRegistry`s: a public "GHCR" that
  redirects blob reads to a CDN, and a private registry that wants a login to push.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Archeto.Test.FakeOciRegistry
  alias Archeto.Worker.CliSet
  alias Archeto.Worker.CliSetFixture
  alias Archeto.Worker.Image.Composer
  alias Archeto.Worker.Image.Registry

  @moduletag :tmp_dir

  @password "s3cr3t-NEVER-LOGGED"
  @version "0.6.72"
  @base_repo "archeto/archeto-worker-base"
  @target "registry.test/arbiter/vstim/worker"
  @target_repo "arbiter/vstim/worker"
  @docker_manifest "application/vnd.docker.distribution.manifest.v2+json"
  @docker_config "application/vnd.docker.container.image.v1+json"
  @docker_layer "application/vnd.docker.image.rootfs.diff.tar.gzip"
  @oci_index "application/vnd.oci.image.index.v1+json"

  setup %{tmp_dir: tmp} do
    agent = start_supervised!(FakeOciRegistry)
    FakeOciRegistry.add(agent, "ghcr.test", auth: :bearer, anonymous_pull: true, cdn: true)
    FakeOciRegistry.add(agent, "registry.test", auth: :bearer, users: %{"bot" => @password})

    {:ok, cfg} =
      Registry.fetch(
        config: %{registry: "registry.test/arbiter", username: "bot", password: @password}
      )

    test_pid = self()

    opts =
      [
        version: @version,
        worker_repository: "ghcr.test/" <> @base_repo,
        req_options: [plug: FakeOciRegistry.plug(agent)],
        scratch: Path.join(tmp, "scratch"),
        # The server image has no container tool: any call is a failure.
        runner: fn cmd, args, _opts ->
          send(test_pid, {:ran, cmd, args})
          {"#{cmd}: not found", 127}
        end
      ] ++ CliSetFixture.put(tmp)

    plan = %{
      tag: "localhost/arbiter-dev/release:0a1b2c3d4e5f",
      name: "release",
      hash: "0a1b2c3d4e5f",
      containerfile: nil,
      build_args: [],
      source: :generated,
      base: nil,
      composed: true
    }

    ctx = %{plan: plan, repo: "vstim", repo_path: "/repo", base: "main", seed_paths: nil}
    {:ok, agent: agent, cfg: cfg, opts: opts, ctx: ctx, tmp: tmp}
  end

  describe "publish_image/3" do
    test "pushes the release base plus one CLI layer to nodes.registry, by digest, " <>
           "without a container tool",
         ctx do
      base = put_base(ctx.agent)
      set = cli_set(ctx.opts)

      assert {:ok, result} = Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      tag = String.slice(base.digest, 7, 12) <> "-cli" <> set.set8
      assert result.tag_ref == @target <> ":" <> tag
      assert {@docker_manifest, manifest_bytes} = pushed_manifest(ctx.agent, tag)
      assert result.ref == @target <> "@" <> FakeOciRegistry.digest(manifest_bytes)

      manifest = Jason.decode!(manifest_bytes)
      assert manifest["mediaType"] == @docker_manifest
      [cli_layer | base_layers] = Enum.reverse(manifest["layers"])
      assert Enum.reverse(base_layers) == base.layers
      assert cli_layer["mediaType"] == @docker_layer
      assert manifest["config"]["mediaType"] == @docker_config

      # Every blob the manifest names is in the private repository.
      blobs = FakeOciRegistry.blobs(ctx.agent, "registry.test", @target_repo)

      for d <- [manifest["config"] | manifest["layers"]],
          do: assert(byte_size(Map.fetch!(blobs, d["digest"])) == d["size"])

      # The one layer holds the pinned CLIs, byte for byte, under /opt/arbiter/cli.
      files = untar(Map.fetch!(blobs, cli_layer["digest"]))

      for cli <- set.clis, f <- cli.files do
        assert Map.fetch!(files, ~c"opt/arbiter/cli/" ++ to_charlist(f.name)) ==
                 File.read!(Path.join([set.dir, cli.name, f.name]))
      end

      config = Jason.decode!(Map.fetch!(blobs, manifest["config"]["digest"]))
      labels = config["config"]["Labels"]
      assert labels["arbiter.cli-set"] == set.set8
      assert labels["arbiter.base-image"] == "ghcr.test/#{@base_repo}@#{base.digest}"
      assert labels["arbiter.runtime-contract"] == "1"
      assert config["config"]["User"] == "10001"

      assert [
               %{layer: :toolchain, ref: base_ref, digest: base_digest},
               %{layer: :cli, ref: cli_ref, tag: ^tag}
             ] = result.layers

      assert base_ref == "ghcr.test/#{@base_repo}@#{base.digest}"
      assert base_digest == base.digest
      assert cli_ref == result.ref
      assert result.tag == ctx.ctx.plan.tag
      assert result.cli_set == set.set8
      assert result.providers == CliSet.providers(set)
      assert "claude" in result.providers
      assert Enum.map(result.clis, & &1.name) == Enum.map(set.clis, & &1.name)
      assert %{status: :skipped, reason: reason, excluded: []} = result.seed
      assert reason =~ "pod mode"

      refute_received {:ran, _, _}
    end

    test "the same inputs give the same layer and manifest digest; a second compose " <>
           "uploads nothing new",
         ctx do
      put_base(ctx.agent)

      assert {:ok, first} = Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)
      writes = length(FakeOciRegistry.writes(ctx.agent, "registry.test"))

      # Materialized again elsewhere, with other mtimes and modes on disk.
      sets = Path.join(ctx.tmp, "other-sets")
      opts = Keyword.put(ctx.opts, :cli_sets_root, sets)
      set = cli_set(opts)

      for cli <- set.clis, f <- cli.files do
        path = Path.join([set.dir, cli.name, f.name])
        File.touch!(path, {{2031, 7, 1}, {12, 0, 0}})
        File.chmod!(path, 0o700)
      end

      assert {:ok, second} = Composer.publish_image(ctx.ctx, ctx.cfg, opts)
      assert second.ref == first.ref
      assert second.tag_ref == first.tag_ref

      # Only the manifest was written again: every blob was already there.
      again = Enum.drop(FakeOciRegistry.writes(ctx.agent, "registry.test"), writes)
      assert [%{method: "PUT", path: "/v2/" <> path}] = again
      assert path =~ "/manifests/"
    end

    test "an index base gives the entry for the CLI set's platform, not the attestation",
         ctx do
      arm = put_base(ctx.agent, arch: "arm64", tags: [], seed: "arm")
      amd = put_base(ctx.agent, tags: [], seed: "amd")

      index =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "mediaType" => @oci_index,
          "manifests" => [
            entry(arm, "linux", "arm64"),
            entry(%{digest: digest("attestation"), size: 11}, "unknown", "unknown"),
            entry(amd, "linux", "amd64")
          ]
        })

      FakeOciRegistry.put_manifest(ctx.agent, "ghcr.test", @base_repo, @oci_index, index, [
        @version
      ])

      assert {:ok, result} = Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      {_type, bytes} =
        pushed_manifest(ctx.agent, result.tag_ref |> String.split(":") |> List.last())

      manifest = Jason.decode!(bytes)
      assert Enum.drop(manifest["layers"], -1) == amd.layers
      assert [%{layer: :toolchain, digest: digest} | _] = result.layers
      assert digest == amd.digest
    end

    test "a base for another platform is refused before anything is pushed", ctx do
      put_base(ctx.agent, arch: "arm64")

      assert {:error, {:platform_mismatch, "linux-x64", "linux/arm64"}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      assert FakeOciRegistry.writes(ctx.agent, "registry.test") == []
    end

    test "a base index without the platform says which it has", ctx do
      arm = put_base(ctx.agent, arch: "arm64", tags: [])

      index =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "mediaType" => @oci_index,
          "manifests" => [entry(arm, "linux", "arm64")]
        })

      FakeOciRegistry.put_manifest(ctx.agent, "ghcr.test", @base_repo, @oci_index, index, [
        @version
      ])

      assert {:error, {:platform_not_in_base, "linux-x64", ["linux/arm64"]}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      assert FakeOciRegistry.writes(ctx.agent, "registry.test") == []
    end

    test "a base layer of the right size but other bytes is refused by its digest, " <>
           "and nothing is tagged",
         ctx do
      base = put_base(ctx.agent)
      [first | _] = base.layers
      other = String.duplicate("e", first["size"])
      FakeOciRegistry.tamper(ctx.agent, "ghcr.test", {@base_repo, first["digest"]}, other)

      assert {:error, {:base_unreadable, _ref, {:digest_mismatch, digest, actual}}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      assert digest == first["digest"]
      assert actual == FakeOciRegistry.digest(other)

      refute Enum.any?(
               FakeOciRegistry.writes(ctx.agent, "registry.test"),
               &(&1.path =~ "/manifests/")
             )
    end

    test "a base layer of another size fails the compose and tags nothing", ctx do
      base = put_base(ctx.agent)
      [first | _] = base.layers
      FakeOciRegistry.tamper(ctx.agent, "ghcr.test", {@base_repo, first["digest"]}, "evil")

      assert {:error, {:base_unreadable, ref, {:size_mismatch, digest, _, _}}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      assert ref == "ghcr.test/#{@base_repo}@#{base.digest}"
      assert digest == first["digest"]

      refute Enum.any?(
               FakeOciRegistry.writes(ctx.agent, "registry.test"),
               &(&1.path =~ "/manifests/")
             )
    end

    test "a base config of a shape the composer cannot carry through is typed, " <>
           "and nothing is pushed",
         ctx do
      put_base(ctx.agent, config: &put_in(&1, ["config", "Env"], %{"PATH" => "/bin"}))

      assert {:error, {:base_unreadable, _ref, {:bad_config, "sha256:" <> _, "config.Env"}}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      assert FakeOciRegistry.writes(ctx.agent, "registry.test") == []
    end

    test "an unpublished release base is the release error, typed", ctx do
      assert {:error, {:image_not_published, tag_ref}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      assert tag_ref == "ghcr.test/#{@base_repo}:#{@version}"
    end
  end

  describe "pinned CLI sources" do
    test "a CLI cache file that fails its hash fails the build, typed, and pushes nothing",
         ctx do
      put_base(ctx.agent)
      # The cache is content-addressed: the claude object is named by its pinned sha256.
      sha = :crypto.hash(:sha256, "claude-binary-2.1.310") |> Base.encode16(case: :lower)
      cached = Path.join([ctx.tmp, "cli-cache", "objects", binary_part(sha, 0, 2), sha])
      size = File.stat!(cached).size
      File.chmod!(cached, 0o644)
      File.write!(cached, String.duplicate("x", size))

      assert {:error, {:cli_unavailable, {:cli_cache_corrupt, "claude", _}}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      assert FakeOciRegistry.writes(ctx.agent, "registry.test") == []
      assert FakeOciRegistry.requests(ctx.agent, "registry.test") == []
    end
  end

  describe "credentials" do
    test "the login reaches nodes.registry through the auth file alone: never GHCR, the " <>
           "CDN, a log line or the result",
         ctx do
      put_base(ctx.agent)

      log =
        capture_log(fn ->
          assert {:ok, result} = Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)
          refute inspect(result) =~ @password
        end)

      refute log =~ @password
      refute log =~ Base.encode64("bot:" <> @password)

      basic = "Basic " <> Base.encode64("bot:" <> @password)

      # The token realm of nodes.registry is the one place the login went.
      assert [%{path: "/token", authorization: ^basic} | _] =
               Enum.filter(
                 FakeOciRegistry.requests(ctx.agent, "registry.test"),
                 &(&1.authorization == basic)
               )

      for r <- FakeOciRegistry.requests(ctx.agent, "registry.test"),
          r.authorization == basic,
          do: assert(r.path == "/token")

      for r <- FakeOciRegistry.requests(ctx.agent, "ghcr.test") do
        refute r.authorization == basic
        if r.cdn, do: assert(r.authorization == nil)
      end

      # The auth file's directory is gone, and nothing ran (no argv, no environment).
      assert Path.wildcard(Path.join(Keyword.fetch!(ctx.opts, :scratch), "registry-auth-*")) == []
      refute Enum.any?(System.get_env(), fn {_k, v} -> v =~ @password end)
      refute_received {:ran, _, _}
    end

    test "a refusal the registry echoes a credential into is redacted", ctx do
      put_base(ctx.agent)

      FakeOciRegistry.fail(
        ctx.agent,
        "registry.test",
        {"PUT", :manifest},
        {500,
         ~s({"errors":[{"code":"UNKNOWN","message":"proxy saw {{authorization}} and #{@password}"}]})}
      )

      assert {:error, {:push_failed, tag_ref, 500, detail}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      assert tag_ref =~ @target <> ":"
      refute detail =~ @password
      refute detail =~ "tok-"
      assert detail =~ "[REDACTED]"
    end

    test "a login nodes.registry refuses is a typed refusal, not a crash", ctx do
      put_base(ctx.agent)

      {:ok, cfg} =
        Registry.fetch(
          config: %{registry: "registry.test/arbiter", username: "bot", password: "wrong"}
        )

      assert {:error, {:registry_denied, @target, 401}} =
               Composer.publish_image(ctx.ctx, cfg, ctx.opts)

      assert FakeOciRegistry.writes(ctx.agent, "registry.test") == []
    end

    # Review of bd-iy285l: `:insecure?` is the release base's (a plain-http mirror). It made
    # the push session insecure too, which sends the login to a plain-http token realm.
    test "an insecure release mirror does not make nodes.registry insecure", ctx do
      put_base(ctx.agent)

      FakeOciRegistry.add(ctx.agent, "registry.test",
        auth: :bearer,
        users: %{"bot" => @password},
        realm: "http://registry.test/token"
      )

      opts = Keyword.put(ctx.opts, :insecure?, true)

      assert {:error, {:registry_denied, @target, _}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, opts)

      refute Enum.any?(
               FakeOciRegistry.requests(ctx.agent, "registry.test"),
               &(&1.path == "/token" and match?("Basic " <> _, &1.authorization || ""))
             )

      assert FakeOciRegistry.writes(ctx.agent, "registry.test") == []
    end

    test "a scratch directory that cannot be made is a typed error, and nothing is pushed",
         ctx do
      put_base(ctx.agent)
      blocker = Path.join(ctx.tmp, "a-file")
      File.write!(blocker, "x")
      opts = Keyword.put(ctx.opts, :scratch, Path.join(blocker, "scratch"))

      assert {:error, {:scratch_unwritable, :enotdir}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, opts)

      assert FakeOciRegistry.writes(ctx.agent, "registry.test") == []
    end

    # Review of bd-iy285l: a flight the publisher stops at its timeout is killed, so its
    # `after` blocks never run and its auth file (base64 user:password) and compose
    # directory stay. The next compose removes those a day old; nothing else.
    test "a compose removes the auth files and compose directories a killed one left", ctx do
      put_base(ctx.agent)
      scratch = Keyword.fetch!(ctx.opts, :scratch)
      old = Enum.map(["registry-auth-old", "compose-old"], &Path.join(scratch, &1))
      fresh = Enum.map(["registry-auth-fresh", "compose-fresh"], &Path.join(scratch, &1))
      unrelated = Path.join(scratch, "unrelated-old")

      for dir <- old ++ fresh ++ [unrelated] do
        File.mkdir_p!(dir)
        File.write!(Path.join(dir, "auth.json"), "{}")
      end

      two_days_ago = System.os_time(:second) - 2 * 86_400
      for dir <- [unrelated | old], do: File.touch!(dir, two_days_ago)

      assert {:ok, _} = Composer.publish_image(ctx.ctx, ctx.cfg, ctx.opts)

      for dir <- old, do: refute(File.exists?(dir), dir)
      for dir <- [unrelated | fresh], do: assert(File.exists?(dir), dir)
    end

    test "an unreachable nodes.registry is typed", ctx do
      put_base(ctx.agent)
      fake = FakeOciRegistry.plug(ctx.agent)

      plug = fn conn ->
        if conn.host == "registry.test",
          do: Req.Test.transport_error(conn, :econnrefused),
          else: fake.(conn)
      end

      opts = Keyword.put(ctx.opts, :req_options, plug: plug)

      assert {:error, {:registry_unreachable, "registry.test", :econnrefused}} =
               Composer.publish_image(ctx.ctx, ctx.cfg, opts)
    end
  end

  # -- helpers -------------------------------------------------------------------------

  # A release worker base on "GHCR" (`FakeOciRegistry.put_image/4`: two gzip layers, a
  # config like the generated base's), tagged with the release version.
  defp put_base(agent, opts \\ []),
    do:
      FakeOciRegistry.put_image(
        agent,
        "ghcr.test",
        @base_repo,
        Keyword.put_new(opts, :tags, [@version])
      )

  defp entry(%{digest: digest, size: size}, os, arch),
    do: %{
      "mediaType" => @docker_manifest,
      "digest" => digest,
      "size" => size,
      "platform" => %{"os" => os, "architecture" => arch}
    }

  defp pushed_manifest(agent, tag),
    do: FakeOciRegistry.manifest(agent, "registry.test", @target_repo, tag)

  defp cli_set(opts) do
    {:ok, set} = CliSet.resolve(opts)
    {:ok, set} = CliSet.materialize(set, verify: true)
    set
  end

  defp untar(gz) do
    {:ok, files} = :erl_tar.extract({:binary, :zlib.gunzip(gz)}, [:memory])
    Map.new(files)
  end

  defp digest(bytes), do: FakeOciRegistry.digest(bytes)
end
