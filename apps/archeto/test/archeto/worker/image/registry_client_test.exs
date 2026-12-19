defmodule Archeto.Worker.Image.RegistryClientTest do
  @moduledoc """
  bd-iy285l: the OCI distribution API over plain HTTP, what a pod-mode server (no podman,
  skopeo or buildah) reads the release base with and pushes its composed run image
  through. Every request goes to `FakeOciRegistry` through `:req_options`.

  The push login comes only from the auth file `Registry.with_authfile/3` writes, is sent
  only to that registry (and its token realm, over TLS), never to a redirect target or
  another registry, and never comes back in an error or `inspect`.
  """

  use ExUnit.Case, async: true

  alias Archeto.Test.FakeOciRegistry
  alias Archeto.Worker.Image.Registry
  alias Archeto.Worker.Image.RegistryClient

  @moduletag :tmp_dir

  @password "s3cr3t-NEVER-LOGGED"
  @repo "arbiter/vstim/worker"
  @base_repo "archeto/archeto-worker-base"

  setup %{tmp_dir: tmp} do
    agent = start_supervised!(FakeOciRegistry)
    FakeOciRegistry.add(agent, "ghcr.test", auth: :bearer, anonymous_pull: true, cdn: true)
    FakeOciRegistry.add(agent, "registry.test", auth: :bearer, users: %{"bot" => @password})

    {:ok, cfg} =
      Registry.fetch(
        config: %{registry: "registry.test/arbiter", username: "bot", password: @password}
      )

    {:ok,
     agent: agent,
     cfg: cfg,
     scratch: Path.join(tmp, "scratch"),
     req: [plug: FakeOciRegistry.plug(agent)]}
  end

  defp open_base(ctx), do: RegistryClient.open("ghcr.test", @base_repo, req_options: ctx.req)

  # A push session the way the composer opens one: inside `Registry.with_authfile/3`.
  defp with_target(ctx, fun) do
    Registry.with_authfile(ctx.cfg, ctx.scratch, fn authfile ->
      {:ok, session} =
        RegistryClient.open("registry.test", @repo,
          push: true,
          authfile: authfile,
          req_options: ctx.req,
          redact: &Registry.redact(&1, ctx.cfg)
        )

      fun.(session)
    end)
  end

  defp basic, do: "Basic " <> Base.encode64("bot:" <> @password)

  describe "open/3" do
    test "reads a public repository with an anonymous token and sends no login", ctx do
      digest = FakeOciRegistry.put_blob(ctx.agent, "ghcr.test", @base_repo, "hello")

      assert {:ok, session} = open_base(ctx)
      assert {:ok, "hello"} = RegistryClient.blob(session, digest, 5)

      requests = FakeOciRegistry.requests(ctx.agent, "ghcr.test")
      assert Enum.any?(requests, &(&1.path == "/token" and &1.authorization == nil))
      refute Enum.any?(requests, &match?("Basic " <> _, &1.authorization || ""))
    end

    test "takes the login from the auth file, and sends it to that registry's realm alone", ctx do
      with_target(ctx, fn session ->
        assert {:ok, false} = RegistryClient.blob_exists?(session, digest("x"))
      end)

      token_requests =
        ctx.agent
        |> FakeOciRegistry.requests("registry.test")
        |> Enum.filter(&(&1.path == "/token"))

      assert [%{authorization: auth, query: query}] = token_requests
      assert auth == basic()
      assert query =~ "scope=repository%3Aarbiter%2Fvstim%2Fworker%3Apull%2Cpush"

      # Every API call carries the token, never the password.
      for r <- FakeOciRegistry.requests(ctx.agent, "registry.test"), r.path != "/token" do
        refute r.authorization == basic()
      end

      assert FakeOciRegistry.requests(ctx.agent, "ghcr.test") == []
    end

    test "an auth file without an entry for the host opens an anonymous session", ctx do
      Registry.with_authfile(ctx.cfg, ctx.scratch, fn authfile ->
        assert {:ok, _session} =
                 RegistryClient.open("ghcr.test", @base_repo,
                   authfile: authfile,
                   req_options: ctx.req
                 )
      end)

      refute Enum.any?(
               FakeOciRegistry.requests(ctx.agent, "ghcr.test"),
               &match?("Basic " <> _, &1.authorization || "")
             )
    end

    test "a push without a login to a registry that wants one is denied", ctx do
      assert {:error, {:denied, 401}} =
               RegistryClient.open("registry.test", @repo, push: true, req_options: ctx.req)
    end

    test "a token realm on plain http is never sent the login", ctx do
      FakeOciRegistry.add(ctx.agent, "plain.test",
        auth: :bearer,
        users: %{"bot" => @password},
        realm: "http://plain.test/token"
      )

      {:ok, cfg} =
        Registry.fetch(config: %{registry: "plain.test", username: "bot", password: @password})

      Registry.with_authfile(cfg, ctx.scratch, fn authfile ->
        assert {:error, {:denied, 401}} =
                 RegistryClient.open("plain.test", @repo,
                   push: true,
                   authfile: authfile,
                   req_options: ctx.req
                 )
      end)

      refute Enum.any?(
               FakeOciRegistry.requests(ctx.agent, "plain.test"),
               &(&1.authorization == basic())
             )
    end

    test "a registry with Basic auth gets the login on its own requests", ctx do
      FakeOciRegistry.add(ctx.agent, "basic.test", auth: :basic, users: %{"bot" => @password})

      {:ok, cfg} =
        Registry.fetch(config: %{registry: "basic.test", username: "bot", password: @password})

      Registry.with_authfile(cfg, ctx.scratch, fn authfile ->
        {:ok, session} =
          RegistryClient.open("basic.test", @repo,
            push: true,
            authfile: authfile,
            req_options: ctx.req
          )

        assert :ok = RegistryClient.upload(session, digest("b"), {:binary, "b"})
      end)

      assert Map.has_key?(FakeOciRegistry.blobs(ctx.agent, "basic.test", @repo), digest("b"))
    end

    test "inspect never shows the login or the token", ctx do
      with_target(ctx, fn session ->
        text = inspect(session)
        refute text =~ @password
        refute text =~ "tok-"
      end)
    end

    test "an unreachable registry is :unreachable", ctx do
      req = [plug: fn conn -> Req.Test.transport_error(conn, :econnrefused) end]

      assert {:error, {:unreachable, :econnrefused}} =
               RegistryClient.open("ghcr.test", @base_repo, req_options: req)

      _ = ctx
    end
  end

  describe "manifest/2" do
    test "answers the body, its content type and digest", ctx do
      body = ~s({"schemaVersion":2})

      digest =
        FakeOciRegistry.put_manifest(
          ctx.agent,
          "ghcr.test",
          @base_repo,
          "application/vnd.oci.image.manifest.v1+json",
          body,
          ["0.6.72"]
        )

      {:ok, session} = open_base(ctx)

      assert {:ok,
              %{
                body: ^body,
                digest: ^digest,
                content_type: "application/vnd.oci.image.manifest.v1+json"
              }} =
               RegistryClient.manifest(session, digest)

      assert {:ok, %{digest: ^digest}} = RegistryClient.manifest(session, "0.6.72")
    end

    test "by digest, bytes that do not hash to it are refused", ctx do
      body = ~s({"schemaVersion":2})

      digest =
        FakeOciRegistry.put_manifest(
          ctx.agent,
          "ghcr.test",
          @base_repo,
          "application/vnd.oci.image.manifest.v1+json",
          body
        )

      FakeOciRegistry.tamper(
        ctx.agent,
        "ghcr.test",
        {@base_repo, digest},
        ~s({"schemaVersion":2,"evil":1})
      )

      {:ok, session} = open_base(ctx)

      assert {:error, {:digest_mismatch, ^digest, _other}} =
               RegistryClient.manifest(session, digest)
    end

    test "an unknown manifest is :not_found", ctx do
      {:ok, session} = open_base(ctx)
      assert {:error, :not_found} = RegistryClient.manifest(session, digest("nope"))
    end
  end

  describe "download/4" do
    test "streams a blob to a file through the CDN redirect, sending the CDN no credential",
         ctx do
      bytes = :crypto.strong_rand_bytes(3_000_000)
      digest = FakeOciRegistry.put_blob(ctx.agent, "ghcr.test", @base_repo, bytes)
      {:ok, session} = open_base(ctx)
      path = Path.join(ctx.tmp_dir, "blob")

      assert :ok = RegistryClient.download(session, digest, byte_size(bytes), path)
      assert File.read!(path) == bytes

      requests = FakeOciRegistry.requests(ctx.agent, "ghcr.test")
      assert [%{authorization: nil}] = Enum.filter(requests, & &1.cdn)
      assert Enum.any?(requests, &(not &1.cdn and match?("Bearer " <> _, &1.authorization || "")))
    end

    test "bytes that are not the blob are refused and leave no file", ctx do
      digest = FakeOciRegistry.put_blob(ctx.agent, "ghcr.test", @base_repo, "good")
      FakeOciRegistry.tamper(ctx.agent, "ghcr.test", {@base_repo, digest}, "evil")
      {:ok, session} = open_base(ctx)
      path = Path.join(ctx.tmp_dir, "blob")

      assert {:error, {:digest_mismatch, ^digest, _}} =
               RegistryClient.download(session, digest, 4, path)

      refute File.exists?(path)
    end

    test "a body longer than the descriptor says is cut off and refused", ctx do
      digest = FakeOciRegistry.put_blob(ctx.agent, "ghcr.test", @base_repo, "good")

      FakeOciRegistry.tamper(
        ctx.agent,
        "ghcr.test",
        {@base_repo, digest},
        String.duplicate("x", 10_000)
      )

      {:ok, session} = open_base(ctx)
      path = Path.join(ctx.tmp_dir, "blob")

      assert {:error, {:size_mismatch, ^digest, 4, _}} =
               RegistryClient.download(session, digest, 4, path)

      refute File.exists?(path)
    end
  end

  describe "upload/3, blob_exists?/2 and put_manifest/4" do
    test "uploads blobs (from memory and from a file) and a manifest by tag", ctx do
      file = Path.join(ctx.tmp_dir, "layer")
      File.write!(file, String.duplicate("L", 200_000))
      layer = FakeOciRegistry.digest(File.read!(file))
      config = ~s({"architecture":"amd64"})

      manifest =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "mediaType" => "application/vnd.oci.image.manifest.v1+json",
          "config" => %{
            "mediaType" => "application/vnd.oci.image.config.v1+json",
            "digest" => digest(config),
            "size" => byte_size(config)
          },
          "layers" => [
            %{
              "mediaType" => "application/vnd.oci.image.layer.v1.tar+gzip",
              "digest" => layer,
              "size" => 200_000
            }
          ]
        })

      with_target(ctx, fn session ->
        assert {:ok, false} = RegistryClient.blob_exists?(session, layer)
        assert :ok = RegistryClient.upload(session, layer, {:file, file, 200_000})
        assert {:ok, true} = RegistryClient.blob_exists?(session, layer)
        assert :ok = RegistryClient.upload(session, digest(config), {:binary, config})

        assert {:ok, digest} =
                 RegistryClient.put_manifest(
                   session,
                   "abc-cli1234",
                   "application/vnd.oci.image.manifest.v1+json",
                   manifest
                 )

        assert digest == digest(manifest)
      end)

      assert {"application/vnd.oci.image.manifest.v1+json", ^manifest} =
               FakeOciRegistry.manifest(ctx.agent, "registry.test", @repo, "abc-cli1234")
    end

    test "a manifest naming a blob the repository lacks is the registry's error, typed", ctx do
      manifest =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "config" => %{"digest" => digest("c")},
          "layers" => []
        })

      with_target(ctx, fn session ->
        assert {:error, {:http_status, 400, detail}} =
                 RegistryClient.put_manifest(
                   session,
                   "t",
                   "application/vnd.oci.image.manifest.v1+json",
                   manifest
                 )

        assert detail =~ "MANIFEST_BLOB_UNKNOWN"
      end)
    end
  end

  describe "errors" do
    test "an error body that echoes the credential never carries it back", ctx do
      FakeOciRegistry.fail(
        ctx.agent,
        "registry.test",
        {"POST", :upload},
        {500,
         "proxy says: {{authorization}} / #{@password} / #{Base.encode64("bot:" <> @password)}"}
      )

      with_target(ctx, fn session ->
        assert {:error, {:http_status, 500, detail}} =
                 RegistryClient.upload(session, digest("b"), {:binary, "b"})

        refute detail =~ @password
        refute detail =~ Base.encode64("bot:" <> @password)
        refute detail =~ "tok-"
        assert detail =~ "[REDACTED]"
      end)
    end

    test "a token the registry stops honouring is renewed once and the call retried", ctx do
      with_target(ctx, fn session ->
        FakeOciRegistry.revoke_tokens(ctx.agent, "registry.test")
        assert :ok = RegistryClient.upload(session, digest("b"), {:binary, "b"})
      end)

      tokens =
        ctx.agent
        |> FakeOciRegistry.requests("registry.test")
        |> Enum.filter(&(&1.path == "/token"))

      assert length(tokens) == 2
    end

    test "a registry that answers the ping openly and challenges on the repository is " <>
           "logged in on that first challenge",
         ctx do
      FakeOciRegistry.add(ctx.agent, "registry.test",
        auth: :bearer,
        users: %{"bot" => @password},
        ping: :open
      )

      with_target(ctx, fn session ->
        assert :ok = RegistryClient.upload(session, digest("b"), {:binary, "b"})
      end)

      assert [%{authorization: auth, query: query}] =
               ctx.agent
               |> FakeOciRegistry.requests("registry.test")
               |> Enum.filter(&(&1.path == "/token"))

      assert auth == basic()
      assert query =~ "pull%2Cpush"
      assert Map.has_key?(FakeOciRegistry.blobs(ctx.agent, "registry.test", @repo), digest("b"))
    end

    # Review of bd-iy285l: the text was cut (300 or 500 characters) before it was
    # scrubbed, so a secret straddling the cut left its start behind.
    test "a credential straddling where the error text is cut leaves none of itself", ctx do
      FakeOciRegistry.fail(
        ctx.agent,
        "registry.test",
        {"POST", :upload},
        {500, String.duplicate("x", 295) <> @password <> " and more"}
      )

      with_target(ctx, fn session ->
        assert {:error, {:http_status, 500, detail}} =
                 RegistryClient.upload(session, digest("b"), {:binary, "b"})

        refute detail =~ String.slice(@password, 0, 5)
      end)

      b64 = Base.encode64("bot:" <> @password)
      message = String.duplicate("y", 480) <> " " <> b64
      errors = Jason.encode!(%{"errors" => [%{"code" => "DENIED", "message" => message}]})
      FakeOciRegistry.fail(ctx.agent, "registry.test", {"POST", :upload}, {500, errors})

      with_target(ctx, fn session ->
        assert {:error, {:http_status, 500, detail}} =
                 RegistryClient.upload(session, digest("b"), {:binary, "b"})

        refute detail =~ String.slice(b64, 0, 6)
      end)
    end

    test "a long secret cut off where the error body stops being read is not left behind",
         ctx do
      long = "L0ng-" <> String.duplicate("p", 1_895)

      assert {:error, {:http_status, 500, detail}} =
               basic_blob_error(ctx, long, String.duplicate("x", 250) <> long <> " trailing")

      refute detail =~ "L0ng-ppp"
    end

    test "a password the registry echoes JSON-escaped is scrubbed in that form too", ctx do
      password = ~S(pa"ss\word-ESCAPED-123)
      escaped = password |> Jason.encode!() |> String.slice(1..-2//1)
      # Cut short, so not JSON: shown as it came.
      body = ~s({"errors":[{"code":"UNAUTHORIZED","message":"bad login ) <> escaped

      assert {:error, {:http_status, 500, detail}} = basic_blob_error(ctx, password, body)
      refute detail =~ "ESCAPED-123"
    end

    test "error entries of an unexpected shape are shown, not a crash", ctx do
      FakeOciRegistry.fail(
        ctx.agent,
        "registry.test",
        {"POST", :upload},
        {500, ~s({"errors":["plain",{"code":{"nested":1},"message":["m"]},3]})}
      )

      with_target(ctx, fn session ->
        assert {:error, {:http_status, 500, detail}} =
                 RegistryClient.upload(session, digest("b"), {:binary, "b"})

        assert detail =~ "plain"
      end)
    end

    test "a token realm that is not an http(s) URL is refused, not requested", ctx do
      FakeOciRegistry.add(ctx.agent, "odd.test",
        auth: :bearer,
        anonymous_pull: true,
        realm: "httpx://odd.test/token"
      )

      assert {:error, {:denied, 401}} =
               RegistryClient.open("odd.test", @base_repo, req_options: ctx.req)

      refute Enum.any?(FakeOciRegistry.requests(ctx.agent, "odd.test"), &(&1.path == "/token"))
    end

    # A TLS-terminating proxy that names a plain-http upload URL, or a registry naming
    # another host: the private CLI layer is not sent there, in clear or to a stranger.
    test "an upload location on another origin is refused before the layer is sent", ctx do
      location = "http://registry.test/v2/#{@repo}/blobs/uploads/x?_state=y"

      FakeOciRegistry.fail(
        ctx.agent,
        "registry.test",
        {"POST", :upload},
        {202, "", [{"location", location}]}
      )

      with_target(ctx, fn session ->
        assert {:error, {:http_status, 202, detail}} =
                 RegistryClient.upload(session, digest("b"), {:binary, "b"})

        assert detail =~ "http://registry.test"
      end)

      refute Enum.any?(
               FakeOciRegistry.requests(ctx.agent, "registry.test"),
               &(&1.method == "PUT")
             )
    end

    test "a token answer larger than any token is refused, not read whole", ctx do
      big = Jason.encode!(%{"token" => "t", "padding" => String.duplicate("p", 70_000)})
      FakeOciRegistry.fail(ctx.agent, "registry.test", {"GET", :token}, {200, big})

      Registry.with_authfile(ctx.cfg, ctx.scratch, fn authfile ->
        assert {:error, {:denied, 200}} =
                 RegistryClient.open("registry.test", @repo,
                   push: true,
                   authfile: authfile,
                   req_options: ctx.req
                 )
      end)
    end

    test "a download whose directory cannot be made is a typed error, not a crash", ctx do
      digest = FakeOciRegistry.put_blob(ctx.agent, "ghcr.test", @base_repo, "abc")
      {:ok, session} = open_base(ctx)
      blocker = Path.join(ctx.scratch, "a-file")
      File.mkdir_p!(ctx.scratch)
      File.write!(blocker, "x")

      assert {:error, {:unwritable, _}} =
               RegistryClient.download(session, digest, 3, Path.join([blocker, "sub", "blob"]))
    end
  end

  defp digest(bytes), do: FakeOciRegistry.digest(bytes)

  # A blob GET from a Basic-auth registry whose login is `password`, answered 500 `body`:
  # an error read through the bounded body collector.
  defp basic_blob_error(ctx, password, body) do
    FakeOciRegistry.add(ctx.agent, "basic.test", auth: :basic, users: %{"bot" => password})
    FakeOciRegistry.fail(ctx.agent, "basic.test", {"GET", :blob}, {500, body})

    {:ok, cfg} =
      Registry.fetch(
        config: %{registry: "basic.test/arbiter", username: "bot", password: password}
      )

    Registry.with_authfile(cfg, ctx.scratch, fn authfile ->
      {:ok, session} =
        RegistryClient.open("basic.test", @repo,
          authfile: authfile,
          req_options: ctx.req,
          redact: &Registry.redact(&1, cfg)
        )

      RegistryClient.blob(session, digest("b"), 1)
    end)
  end
end
