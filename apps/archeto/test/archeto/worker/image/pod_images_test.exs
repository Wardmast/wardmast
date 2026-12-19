defmodule Archeto.Worker.Image.PodImagesTest do
  @moduledoc """
  bd-yprynn: a server in a pod has no podman or skopeo, so it names the release's own
  controller and worker-base images by digest over the registry's HTTP API instead of
  building them. Every request goes through `:req_options` (a `:plug`), so this runs
  without a registry or a container tool.
  """

  use ExUnit.Case, async: true

  alias Archeto.Worker.Image.PodImages

  @controller_digest "sha256:" <> String.duplicate("a", 64)
  @worker_digest "sha256:" <> String.duplicate("b", 64)

  # A registry that wants an anonymous bearer token (GHCR does, even for a public package).
  defp registry(published, test_pid \\ self()) do
    fn conn ->
      send(test_pid, {:request, conn.method, conn.request_path})

      case {conn.method, conn.request_path} do
        {"GET", "/token"} ->
          Req.Test.json(conn, %{"token" => "anon"})

        {"HEAD", "/v2/archeto/archeto-controller/manifests/" <> tag} ->
          manifest(conn, published[{:controller, tag}], @controller_digest)

        {"HEAD", "/v2/archeto/archeto-worker-base/manifests/" <> tag} ->
          manifest(conn, published[{:worker, tag}], @worker_digest)

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end
  end

  defp manifest(conn, nil, _digest), do: Plug.Conn.send_resp(conn, 404, "")

  defp manifest(conn, _present, digest) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer anon"] ->
        conn
        |> Plug.Conn.put_resp_header("docker-content-digest", digest)
        |> Plug.Conn.send_resp(200, "")

      _ ->
        conn
        |> Plug.Conn.put_resp_header(
          "www-authenticate",
          ~s(Bearer realm="https://registry.test/token",service="registry.test")
        )
        |> Plug.Conn.send_resp(401, "")
    end
  end

  defp opts(published, extra \\ []) do
    Keyword.merge(
      [
        version: "0.6.72",
        controller_repository: "registry.test/archeto/archeto-controller",
        worker_repository: "registry.test/archeto/archeto-worker-base",
        req_options: [plug: registry(published)]
      ],
      extra
    )
  end

  @all %{{:controller, "0.6.72"} => true, {:worker, "0.6.72"} => true}

  describe "controller/1 and worker/1" do
    test "name the release image by digest, following the registry's anonymous token flow" do
      assert {:ok, controller} = PodImages.controller(opts(@all))
      assert controller.ref == "registry.test/archeto/archeto-controller@" <> @controller_digest
      assert controller.tag == "0.6.72"
      assert controller.tag_ref == "registry.test/archeto/archeto-controller:0.6.72"
      assert [%{layer: :controller, digest: @controller_digest}] = controller.layers
      assert controller.seed.status == :skipped

      assert {:ok, worker} = PodImages.worker(opts(@all))
      assert worker.ref == "registry.test/archeto/archeto-worker-base@" <> @worker_digest

      assert_received {:request, "GET", "/token"}
    end

    test "an image the release never published is a typed error that names the reference" do
      assert {:error, {:image_not_published, "registry.test/archeto/archeto-controller:0.6.72"}} =
               PodImages.controller(opts(%{}))
    end

    test "a registry that cannot be reached is typed, not an exit code" do
      down = fn conn -> Req.Test.transport_error(conn, :econnrefused) end

      assert {:error, {:registry_unreachable, "registry.test", _}} =
               PodImages.controller(opts(@all, req_options: [plug: down]))
    end

    test "an answer without a digest is refused rather than guessed" do
      bare = fn conn -> Plug.Conn.send_resp(conn, 200, "") end

      assert {:error, {:no_digest, "registry.test/archeto/archeto-controller:0.6.72"}} =
               PodImages.controller(opts(@all, req_options: [plug: bare]))
    end

    test "a server whose version is unknown cannot name a release image" do
      assert {:error, :no_release_version} = PodImages.controller(opts(@all, version: nil))
    end
  end

  describe "report/1" do
    test "says which images exist (by digest) and which are missing" do
      published = %{{:controller, "0.6.72"} => true}

      assert %{controller: {:ok, %{ref: ref}}, worker: {:error, {:image_not_published, missing}}} =
               PodImages.report(opts(published))

      assert ref =~ "@" <> @controller_digest
      assert missing == "registry.test/archeto/archeto-worker-base:0.6.72"
    end
  end

  describe "describe_error/1" do
    test "every typed error has a sentence an operator can act on" do
      for reason <- [
            {:image_not_published, "r/x:1"},
            {:registry_unreachable, "r", :nxdomain},
            {:registry_denied, "r/x:1", 403},
            {:no_digest, "r/x:1"},
            :no_release_version,
            {:pod_mode_no_builder,
             %{needs: :worker_image, repo_custom?: false, worker_base: nil}},
            {:pod_mode_no_builder, %{needs: :base_pin, repo_custom?: false, worker_base: nil}},
            {:pod_mode_no_builder, %{needs: :worker_image, repo_custom?: true, worker_base: nil}}
          ] do
        assert is_binary(PodImages.describe_error(reason))
      end
    end

    test "a no-builder answer names what is missing; a repo image names its own cause" do
      assert PodImages.describe_error(
               {:pod_mode_no_builder, %{needs: :base_pin, repo_custom?: false, worker_base: nil}}
             ) =~ "the base_pin cannot be built here"

      assert PodImages.describe_error(
               {:pod_mode_no_builder,
                %{needs: :worker_image, repo_custom?: true, worker_base: nil}}
             ) =~ "a repo's own image"
    end

    test "bd-iy285l: no nodes.registry says the composed run image has nowhere to go" do
      text =
        PodImages.describe_error(
          {:pod_mode_no_builder, %{needs: :registry, repo_custom?: false, worker_base: nil}}
        )

      assert text =~ "nodes.registry is not set"
      assert text =~ "composes"
      refute text =~ "cannot be built here"
    end

    test "bd-iy285l: a local build (`arb image build`) in a pod names what runs instead" do
      text =
        PodImages.describe_error(
          {:pod_mode_no_builder, %{needs: :local_build, repo_custom?: false, worker_base: nil}}
        )

      assert text =~ "podman"
      assert text =~ "composed"
    end
  end

  test "release_ref?/2 accepts only digest refs under the release repositories" do
    o = opts(@all)

    assert PodImages.release_ref?(
             "registry.test/archeto/archeto-controller@" <> @controller_digest,
             o
           )

    assert PodImages.release_ref?(
             "registry.test/archeto/archeto-worker-base@" <> @worker_digest,
             o
           )

    refute PodImages.release_ref?("registry.test/archeto/archeto-controller:0.6.72", o)
    refute PodImages.release_ref?("registry.test/other/img@" <> @controller_digest, o)
    refute PodImages.release_ref?(nil, o)
  end
end
