defmodule Archeto.Worker.Image.Composer.OciTest do
  @moduledoc """
  bd-iy285l: the image config and manifest a pod-mode server writes for its composed run
  image (the release worker base plus one CLI layer). The config must be what the
  primary's generated Containerfile path gives the same base, so a node runs the composed
  image exactly as it would run a podman-built one.
  """

  use ExUnit.Case, async: true

  alias Archeto.Test.ContainerfileConfig
  alias Archeto.Worker.CliSet
  alias Archeto.Worker.CliSetFixture
  alias Archeto.Worker.Image
  alias Archeto.Worker.Image.Composer.Oci
  alias Archeto.Worker.Image.Publisher.Pipeline

  @moduletag :tmp_dir

  @docker_manifest "application/vnd.docker.distribution.manifest.v2+json"
  @docker_config "application/vnd.docker.container.image.v1+json"
  @docker_layer "application/vnd.docker.image.rootfs.diff.tar.gzip"
  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_config "application/vnd.oci.image.config.v1+json"
  @oci_layer "application/vnd.oci.image.layer.v1.tar+gzip"
  @oci_index "application/vnd.oci.image.index.v1+json"

  # debian:trixie-slim, as its own config has it.
  @debian %{
    "architecture" => "amd64",
    "os" => "linux",
    "config" => %{
      "Env" => ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"],
      "Cmd" => ["bash"]
    },
    "created" => "2026-11-17T00:00:00Z",
    "rootfs" => %{"type" => "layers", "diff_ids" => ["sha256:" <> String.duplicate("1", 64)]},
    "history" => [%{"created" => "2026-11-17T00:00:00Z", "created_by" => "# debian.sh"}]
  }

  # The release worker base: what release CI builds from `Image.base_containerfile/1` on it.
  defp release_base_config do
    @debian
    |> ContainerfileConfig.apply(Image.base_containerfile("29"))
    |> put_in(
      ["rootfs", "diff_ids"],
      for(n <- 1..4, do: "sha256:" <> String.duplicate("#{n}", 64))
    )
    |> Map.put("history", for(n <- 1..4, do: %{"created_by" => "step #{n}"}))
  end

  defp base(flavor \\ :docker) do
    {manifest_type, config_type, layer_type} =
      case flavor do
        :docker -> {@docker_manifest, @docker_config, @docker_layer}
        :oci -> {@oci_manifest, @oci_config, @oci_layer}
      end

    %{
      manifest: %{
        flavor: flavor,
        media_type: manifest_type,
        config: %{"mediaType" => config_type, "digest" => digest("cfg"), "size" => 3},
        layers:
          for n <- 1..4 do
            %{"mediaType" => layer_type, "digest" => digest("layer#{n}"), "size" => 100 + n}
          end
      },
      config: release_base_config(),
      ref: "ghcr.io/archeto/archeto-worker-base@" <> digest("base")
    }
  end

  @layer %{
    digest: "sha256:" <> String.duplicate("e", 64),
    diff_id: "sha256:" <> String.duplicate("f", 64),
    size: 4242
  }

  defp set(tmp), do: CliSetFixture.set!(tmp, agy: "1.5.9")

  defp compose(base, set) do
    {:ok, image} = Oci.compose(base, @layer, CliSet.labels(set))
    {image, Jason.decode!(image.config), Jason.decode!(image.manifest)}
  end

  # The generated Containerfile path on a primary: the toolchain layer `Image.plan/3`
  # writes for a repo's `.tool-versions` (on the base), then one `COPY` layer per CLI in
  # churn order, the last carrying the set's labels (`Pipeline.cli_layer_containerfile/3`).
  defp generated(base_config, set, toolchain_containerfile) do
    last = List.last(set.clis)
    config = ContainerfileConfig.apply(base_config, toolchain_containerfile)

    Enum.reduce(set.clis, config, fn cli, config ->
      labels = if cli == last, do: CliSet.labels(set), else: []
      ContainerfileConfig.apply(config, Pipeline.cli_layer_containerfile(cli, "base", labels))
    end)
  end

  # What `Image.plan/3` plans for a repo with `.tool-versions` and no Containerfile.
  defp toolchain_containerfile(tmp) do
    repo = Path.join(tmp, "repo")
    File.mkdir_p!(repo)

    File.write!(
      Path.join(repo, ".tool-versions"),
      "erlang 29.1.1\nelixir 1.20.4-otp-29\nnodejs 22.11.0\n"
    )

    for args <- [["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-q", "-m", "init"]] do
      {_, 0} =
        System.cmd(
          "git",
          ["-C", repo, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false"] ++
            args,
          stderr_to_stdout: true
        )
    end

    pin = {:ok, "sha256:" <> String.duplicate("a", 64)}

    {:ok, plan} =
      Image.plan(repo, "main", pod_mode: false, arb_otp: "29", resolver: fn _ -> pin end)

    assert plan.source == :generated
    plan.containerfile
  end

  describe "compose/3: the config" do
    test "matches the generated Containerfile path field by field (history and rootfs aside)",
         %{tmp_dir: tmp} do
      set = set(tmp)
      base = base()
      {_image, composed, _manifest} = compose(base, set)
      expected = generated(base.config, set, toolchain_containerfile(tmp))

      # Sanity: the base really is the release base (the CLI directory on PATH), and the
      # toolchain layer's MIX_HOME (which the pod spec sets too) is in the reference.
      assert ["PATH=/opt/arbiter/cli:/usr/local/sbin:" <> _ | _] =
               Enum.filter(expected["config"]["Env"], &String.starts_with?(&1, "PATH="))

      assert "MIX_HOME=/opt/toolchain/mix" in expected["config"]["Env"]

      for field <- ["Env", "User", "WorkingDir", "Entrypoint", "Cmd"] do
        assert Map.get(composed["config"], field) == Map.get(expected["config"], field),
               "config.#{field} differs from the generated path's"
      end

      # Every other runtime field, too (ports, volumes, stop signal, ...); labels below.
      assert Map.delete(composed["config"], "Labels") == Map.delete(expected["config"], "Labels")

      top = Enum.uniq(Map.keys(expected) ++ Map.keys(composed))

      for field <- top -- ["history", "rootfs", "created", "config"] do
        assert Map.get(composed, field) == Map.get(expected, field), "#{field} differs"
      end

      for {key, value} <- expected["config"]["Labels"] do
        assert composed["config"]["Labels"][key] == value, "label #{key} differs"
      end
    end

    test "carries the set's labels and names the base it was composed on", %{tmp_dir: tmp} do
      set = set(tmp)
      base = base()
      {_image, config, _manifest} = compose(base, set)
      labels = config["config"]["Labels"]

      assert labels["arbiter.cli-set"] == set.set8
      assert labels["arbiter.cli-providers"] == "claude,codex,gemini"
      assert labels["arbiter.cli.claude.version"] == "2.1.310"
      assert labels["arbiter.cli.claude.integrity"] == "sha512-fixture"
      assert labels["arbiter.runtime-contract"] == "1"
      assert labels["arbiter.base-image"] == base.ref
    end

    # The release base says `org.opencontainers.image.source=https://github.com/Archeto/archeto`
    # (release.yml, checked on ghcr.io 12-19). GHCR links a package with that label to the
    # repository it names and lets it inherit the repository's (public) visibility, so a
    # run image pushed under that owner could turn public on its first push, which no
    # anonymous probe beforehand can see. The run image does not carry it.
    test "drops the base's source label, so GHCR never links the run image to the public " <>
           "release repository",
         %{tmp_dir: tmp} do
      source = %{
        "org.opencontainers.image.source" => "https://github.com/Archeto/archeto",
        "org.opencontainers.image.licenses" => "FSL-1.1-ALv2"
      }

      base = update_in(base().config["config"]["Labels"], &Map.merge(&1, source))
      {_image, config, _manifest} = compose(base, set(tmp))
      labels = config["config"]["Labels"]

      refute Map.has_key?(labels, "org.opencontainers.image.source")
      assert labels["org.opencontainers.image.licenses"] == "FSL-1.1-ALv2"
      assert labels["arbiter.runtime-contract"] == "1"
    end

    test "appends the layer's diff_id and one history entry, created at the epoch",
         %{tmp_dir: tmp} do
      base = base()
      {_image, config, _manifest} = compose(base, set(tmp))

      assert config["rootfs"] == %{
               "type" => "layers",
               "diff_ids" => base.config["rootfs"]["diff_ids"] ++ [@layer.diff_id]
             }

      assert length(config["history"]) == length(base.config["history"]) + 1

      assert %{"created" => "1970-01-01T00:00:00Z", "created_by" => by} =
               List.last(config["history"])

      assert by =~ "/opt/arbiter/cli"
      assert config["created"] == "1970-01-01T00:00:00Z"
    end

    test "a base with no history gets none (the entries must match the layers)", %{tmp_dir: tmp} do
      base = update_in(base().config, &Map.delete(&1, "history"))
      {_image, config, _manifest} = compose(base, set(tmp))
      refute Map.has_key?(config, "history")
    end
  end

  describe "compose/3: the manifest" do
    test "a Docker schema 2 base gives a Docker manifest: base layers verbatim, then the CLI layer",
         %{tmp_dir: tmp} do
      base = base(:docker)
      {image, _config, manifest} = compose(base, set(tmp))

      assert image.media_type == @docker_manifest
      assert manifest["schemaVersion"] == 2
      assert manifest["mediaType"] == @docker_manifest

      assert manifest["config"] == %{
               "mediaType" => @docker_config,
               "digest" => "sha256:" <> sha256(image.config),
               "size" => byte_size(image.config)
             }

      assert manifest["layers"] ==
               base.manifest.layers ++
                 [
                   %{
                     "mediaType" => @docker_layer,
                     "digest" => @layer.digest,
                     "size" => @layer.size
                   }
                 ]

      assert image.config_digest == "sha256:" <> sha256(image.config)
      assert image.manifest_digest == "sha256:" <> sha256(image.manifest)
    end

    test "an OCI base gives an OCI manifest with OCI media types", %{tmp_dir: tmp} do
      {image, _config, manifest} = compose(base(:oci), set(tmp))

      assert image.media_type == @oci_manifest
      assert manifest["mediaType"] == @oci_manifest
      assert manifest["config"]["mediaType"] == @oci_config
      assert List.last(manifest["layers"])["mediaType"] == @oci_layer
    end

    test "the same inputs give byte-identical config and manifest, whatever the base JSON's key order",
         %{tmp_dir: tmp} do
      set = set(tmp)
      {a, _, _} = compose(base(), set)
      # The same base config read back from differently ordered JSON.
      reordered = update_in(base().config, &(&1 |> Enum.reverse() |> Map.new()))
      {b, _, _} = compose(reordered, set)

      assert a.config == b.config
      assert a.manifest == b.manifest
      assert a.manifest_digest == b.manifest_digest
    end
  end

  describe "parse_manifest/2" do
    test "reads a Docker or OCI image manifest, from its mediaType or the Content-Type" do
      body =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "config" => %{"mediaType" => @oci_config, "digest" => digest("c"), "size" => 1},
          "layers" => [%{"mediaType" => @oci_layer, "digest" => digest("l"), "size" => 2}]
        })

      assert {:ok, {:manifest, %{flavor: :oci, media_type: @oci_manifest, layers: [_]}}} =
               Oci.parse_manifest(body, @oci_manifest)

      docker =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "mediaType" => @docker_manifest,
          "config" => %{"mediaType" => @docker_config, "digest" => digest("c"), "size" => 1},
          "layers" => []
        })

      assert {:ok, {:manifest, %{flavor: :docker}}} = Oci.parse_manifest(docker, nil)
    end

    test "an index lists its platform manifests" do
      body = index_body()
      assert {:ok, {:index, entries}} = Oci.parse_manifest(body, @oci_index)
      assert length(entries) == 3
    end

    test "a schema 1 manifest, or a layer type the composer cannot carry, is refused" do
      v1 = Jason.encode!(%{"schemaVersion" => 1, "name" => "x"})

      assert {:error, {:unsupported_manifest, _}} =
               Oci.parse_manifest(v1, "application/vnd.docker.distribution.manifest.v1+prettyjws")

      foreign =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "mediaType" => @docker_manifest,
          "config" => %{"mediaType" => @docker_config, "digest" => digest("c"), "size" => 1},
          "layers" => [
            %{
              "mediaType" => "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip",
              "digest" => digest("l"),
              "size" => 2,
              "urls" => ["https://example.test/l"]
            }
          ]
        })

      assert {:error,
              {:unsupported_layer, "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip"}} =
               Oci.parse_manifest(foreign, nil)
    end

    test "a descriptor whose digest is not a sha256 is refused" do
      body =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "mediaType" => @oci_manifest,
          "config" => %{"mediaType" => @oci_config, "digest" => "sha256:../../etc", "size" => 1},
          "layers" => []
        })

      assert {:error, {:bad_descriptor, _}} = Oci.parse_manifest(body, nil)
    end
  end

  describe "select_platform/2 and check_platform/2" do
    test "an index picks the manifest of the CLI set's platform and skips attestations" do
      {:ok, {:index, entries}} = Oci.parse_manifest(index_body(), @oci_index)

      assert {:ok, %{"digest" => d}} = Oci.select_platform(entries, "linux-x64")
      assert d == digest("amd64")
      assert {:ok, %{"digest" => a}} = Oci.select_platform(entries, "linux-arm64")
      assert a == digest("arm64")
    end

    test "no manifest for the platform is a typed error" do
      {:ok, {:index, entries}} = Oci.parse_manifest(index_body(), @oci_index)
      entries = Enum.reject(entries, &(&1["platform"]["architecture"] == "arm64"))

      assert {:error, {:platform_not_in_base, "linux-arm64", ["linux/amd64"]}} =
               Oci.select_platform(entries, "linux-arm64")
    end

    test "a base config for another architecture than the CLIs' is refused" do
      assert :ok = Oci.check_platform(%{"os" => "linux", "architecture" => "amd64"}, "linux-x64")

      assert {:error, {:platform_mismatch, "linux-arm64", "linux/amd64"}} =
               Oci.check_platform(%{"os" => "linux", "architecture" => "amd64"}, "linux-arm64")
    end
  end

  # Review of bd-iy285l: JSON of an unexpected shape raised (Access on a string, a map
  # interpolated, `length/1` of a non-list) instead of being a typed error.
  describe "base JSON of an unexpected shape" do
    test "select_platform/2 skips index entries it cannot read" do
      entries = [
        "not-an-object",
        %{"platform" => "linux/amd64", "digest" => digest("a"), "size" => 1},
        %{
          "platform" => %{"os" => %{"x" => 1}, "architecture" => "amd64"},
          "digest" => digest("b"),
          "size" => 1
        },
        %{
          "platform" => %{"os" => "linux", "architecture" => "arm64"},
          "mediaType" => @oci_manifest,
          "digest" => digest("c"),
          "size" => 1
        }
      ]

      assert {:error, {:platform_not_in_base, "linux-x64", ["linux/arm64"]}} =
               Oci.select_platform(entries, "linux-x64")
    end

    test "check_platform/2 names an os or architecture that is not a string" do
      assert {:error, {:platform_mismatch, "linux-x64", text}} =
               Oci.check_platform(%{"os" => %{"a" => 1}, "architecture" => 7}, "linux-x64")

      assert text =~ "7"
    end

    test "check_config/1 refuses each shape the composer cannot carry through" do
      good = base().config
      assert :ok = Oci.check_config(good)
      assert :ok = Oci.check_config(Map.delete(good, "config"))

      for {path, value, what} <- [
            {["config"], "x", "config"},
            {["config", "Env"], %{"A" => "1"}, "config.Env"},
            {["config", "Env"], ["A=1", 2], "config.Env"},
            {["config", "Labels"], ["k"], "config.Labels"},
            {["config", "Labels"], %{"k" => 1}, "config.Labels"},
            {["rootfs"], "x", "rootfs.diff_ids"},
            {["rootfs", "diff_ids"], "x", "rootfs.diff_ids"},
            {["rootfs", "diff_ids"], [1], "rootfs.diff_ids"},
            {["os"], 1, "os"},
            {["architecture"], nil, "architecture"}
          ] do
        assert Oci.check_config(put_in(good, path, value)) == {:error, {:bad_config, what}},
               inspect({path, value})
      end

      assert Oci.check_config(["not", "an", "object"]) == {:error, {:bad_config, "config"}}
    end

    test "compose/3 refuses a config it cannot carry through instead of raising" do
      base = put_in(base(), [:config, "rootfs", "diff_ids"], "x")
      assert {:error, {:bad_config, "rootfs.diff_ids"}} = Oci.compose(base, @layer, [])

      base = put_in(base(), [:config, "config", "Env"], %{"PATH" => "/bin"})
      assert {:error, {:bad_config, "config.Env"}} = Oci.compose(base, @layer, [])
    end
  end

  defp index_body do
    Jason.encode!(%{
      "schemaVersion" => 2,
      "mediaType" => @oci_index,
      "manifests" => [
        %{
          "mediaType" => @oci_manifest,
          "digest" => digest("amd64"),
          "size" => 10,
          "platform" => %{"architecture" => "amd64", "os" => "linux"}
        },
        %{
          "mediaType" => @oci_manifest,
          "digest" => digest("arm64"),
          "size" => 10,
          "platform" => %{"architecture" => "arm64", "os" => "linux", "variant" => "v8"}
        },
        %{
          "mediaType" => @oci_manifest,
          "digest" => digest("att"),
          "size" => 10,
          "platform" => %{"architecture" => "unknown", "os" => "unknown"},
          "annotations" => %{"vnd.docker.reference.type" => "attestation-manifest"}
        }
      ]
    })
  end

  defp digest(seed), do: "sha256:" <> sha256(seed)
  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
end
