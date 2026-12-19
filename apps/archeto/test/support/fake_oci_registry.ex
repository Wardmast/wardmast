defmodule Archeto.Test.FakeOciRegistry do
  @moduledoc false
  # A small OCI distribution registry, served as a Req `:plug` (bd-iy285l): what the
  # pod-mode composer reads the release base from and pushes the run image to, with
  # no network. One agent holds any number of registries, keyed by host, so a test can
  # have a public "GHCR" and a private `nodes.registry` side by side.
  #
  # Per registry (`add/3` options):
  #
  #   * `auth:` `:none` (open), `:bearer` (a token realm at `https://<host>/token`, like
  #     GHCR and GitLab) or `:basic`;
  #   * `users:` `%{user => password}`, who may log in (and push);
  #   * `anonymous_pull:` whether an anonymous token may pull (a public registry);
  #   * `cdn:` blob GETs answer 307 to `cdn.<host>`, as GHCR's do;
  #   * `realm:` the token realm (default `https://<host>/token`);
  #   * `ping: :open` answers `GET /v2/` with 200 to anyone, and challenges only on a
  #     repository (some registries do).
  #
  # It enforces what a real registry does: a push needs a token with `push` for the
  # repository, an uploaded blob must hash to its `?digest=`, and a manifest is refused
  # with MANIFEST_BLOB_UNKNOWN while a blob it references is missing from that
  # repository. Every request is logged (`requests/1`) with its Authorization header,
  # so a test can say who was sent which credential. `fail/4` makes one route answer an
  # error; `tamper/4` makes a manifest or blob GET answer other bytes.

  @doc "Start the agent (use with `start_supervised!`)."
  def child_spec(opts),
    do: %{id: Keyword.get(opts, :id, __MODULE__), start: {Agent, :start_link, [fn -> %{} end]}}

  def add(agent, host, opts \\ []) do
    registry = %{
      auth: Keyword.get(opts, :auth, :none),
      users: Keyword.get(opts, :users, %{}),
      anonymous_pull: Keyword.get(opts, :anonymous_pull, false),
      cdn: Keyword.get(opts, :cdn, false),
      realm: Keyword.get(opts, :realm, "https://#{host}/token"),
      ping: Keyword.get(opts, :ping, :auth),
      blobs: %{},
      manifests: %{},
      uploads: %{},
      tokens: %{},
      log: [],
      fail: %{},
      tamper: %{}
    }

    Agent.update(agent, &Map.put(&1, host, registry))
  end

  @doc "The plug to hand Req (`req_options: [plug: FakeOciRegistry.plug(agent)]`)."
  def plug(agent), do: fn conn -> handle(agent, conn) end

  @doc "Every request `host` received, oldest first: `%{method, path, query, authorization}`."
  def requests(agent, host), do: agent |> state(host) |> Map.fetch!(:log) |> Enum.reverse()

  @doc "Requests that write (POST, PUT, PATCH, DELETE) to `host`."
  def writes(agent, host),
    do: Enum.filter(requests(agent, host), &(&1.method in ["POST", "PUT", "PATCH", "DELETE"]))

  def blobs(agent, host, repo), do: agent |> state(host) |> get_in([:blobs, repo]) || %{}

  def manifest(agent, host, repo, ref),
    do: agent |> state(host) |> get_in([:manifests, repo, ref])

  @doc """
  Make `{method, kind}` (`kind` one of `:manifest`, `:blob`, `:upload`, `:token`) answer
  `status`/`body` (and `headers`, if given). `{{authorization}}` in `body` is replaced
  with the request's own Authorization header, as a misbehaving proxy might echo it.
  """
  def fail(agent, host, route, {status, body}), do: fail(agent, host, route, {status, body, []})

  def fail(agent, host, route, {status, body, headers}),
    do: update(agent, host, &put_in(&1, [:fail, route], {status, body, headers}))

  @doc "Forget every token issued so far (they expire)."
  def revoke_tokens(agent, host), do: update(agent, host, &Map.put(&1, :tokens, %{}))

  @doc "Make a GET of `ref` (a manifest or blob digest) in `repo` answer `bytes` instead."
  def tamper(agent, host, {repo, ref}, bytes),
    do: update(agent, host, &put_in(&1, [:tamper, {repo, ref}], bytes))

  @doc "Store a blob directly (a base image's layers and config)."
  def put_blob(agent, host, repo, bytes) do
    digest = digest(bytes)
    update(agent, host, &put_in(&1, [:blobs, Access.key(repo, %{}), digest], bytes))
    digest
  end

  @doc "Store a manifest under `tags` (and its digest)."
  def put_manifest(agent, host, repo, media_type, bytes, tags \\ []) do
    digest = digest(bytes)

    update(agent, host, fn registry ->
      Enum.reduce([digest | tags], registry, fn ref, acc ->
        put_in(acc, [:manifests, Access.key(repo, %{}), ref], {media_type, bytes})
      end)
    end)

    digest
  end

  @docker_manifest "application/vnd.docker.distribution.manifest.v2+json"
  @docker_config "application/vnd.docker.container.image.v1+json"
  @docker_layer "application/vnd.docker.image.rootfs.diff.tar.gzip"

  @doc """
  Store a small worker-base-like image in `repo`: two gzip layers (`:seed` varies their
  bytes), a config for `linux/<:arch>` (default `amd64`) whose `config` has every field
  the composer must carry through unchanged (`Env` with `/opt/arbiter/cli` on `PATH`,
  `User`, `WorkingDir`, `Entrypoint`, the runtime contract label) and a Docker schema 2
  manifest tagged `:tags`. `:config` (a function of the config map) reshapes the config
  before it is stored. `%{digest, size, layers}`, `layers` being the manifest's
  descriptors.
  """
  def put_image(agent, host, repo, opts \\ []) do
    arch = Keyword.get(opts, :arch, "amd64")
    seed = Keyword.get(opts, :seed, "base")
    reshape = Keyword.get(opts, :config, & &1)
    raw = for n <- 1..2, do: "#{seed}-layer-#{n}-" <> String.duplicate("z", 3_000 * n)
    gz = Enum.map(raw, &:zlib.gzip/1)
    Enum.each(gz, &put_blob(agent, host, repo, &1))

    config =
      %{
        "architecture" => arch,
        "os" => "linux",
        "config" => %{
          "Env" => [
            "PATH=/opt/arbiter/cli:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "ARB_CHROME=/usr/bin/chromium"
          ],
          "User" => "10001",
          "WorkingDir" => "/home/worker",
          "Entrypoint" => ["/usr/bin/tini", "--"],
          "Labels" => %{"arbiter.runtime-contract" => "1"}
        },
        "rootfs" => %{"type" => "layers", "diff_ids" => Enum.map(raw, &digest/1)},
        "history" => [%{"created_by" => "FROM debian"}, %{"created_by" => "RUN apt-get"}]
      }
      |> reshape.()
      |> Jason.encode!()

    layers =
      for blob <- gz,
          do: %{"mediaType" => @docker_layer, "digest" => digest(blob), "size" => byte_size(blob)}

    manifest =
      Jason.encode!(%{
        "schemaVersion" => 2,
        "mediaType" => @docker_manifest,
        "config" => %{
          "mediaType" => @docker_config,
          "digest" => put_blob(agent, host, repo, config),
          "size" => byte_size(config)
        },
        "layers" => layers
      })

    tags = Keyword.get(opts, :tags, [])
    digest = put_manifest(agent, host, repo, @docker_manifest, manifest, tags)
    %{digest: digest, size: byte_size(manifest), layers: layers}
  end

  def digest(bytes),
    do: "sha256:" <> (:crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower))

  # -- the plug ----------------------------------------------------------------------

  defp handle(agent, conn) do
    {host, cdn?} =
      case conn.host do
        "cdn." <> origin -> {origin, true}
        host -> {host, false}
      end

    log(agent, host, conn, cdn?)

    if cdn?,
      do: cdn(agent, host, conn),
      else: route(agent, host, conn, Path.split(conn.request_path))
  end

  defp log(agent, host, conn, cdn?) do
    entry = %{
      method: conn.method,
      path: conn.request_path,
      query: conn.query_string,
      cdn: cdn?,
      authorization: List.first(Plug.Conn.get_req_header(conn, "authorization"))
    }

    update(agent, host, &Map.update!(&1, :log, fn log -> [entry | log] end))
  end

  defp route(agent, host, conn, ["/", "token"]), do: token(agent, host, conn)

  defp route(agent, host, conn, ["/", "v2"]) do
    if state(agent, host).ping == :open,
      do: send(conn, 200, "{}"),
      else: with(:ok <- authorize(agent, host, conn, nil, nil), do: send(conn, 200, "{}"))
  end

  defp route(agent, host, conn, ["/", "v2" | rest]) do
    case {conn.method, Enum.reverse(rest)} do
      {"POST", ["uploads", "blobs" | repo]} ->
        start_upload(agent, host, conn, join(repo))

      {"PUT", [uuid, "uploads", "blobs" | repo]} ->
        finish_upload(agent, host, conn, join(repo), uuid)

      {_, [ref, "manifests" | repo]} ->
        manifests(agent, host, conn, join(repo), ref)

      {_, [digest, "blobs" | repo]} ->
        blobs_route(agent, host, conn, join(repo), digest)

      {"GET", ["list", "tags" | repo]} ->
        tags(agent, host, conn, join(repo))

      _ ->
        send(conn, 404, "")
    end
  end

  defp route(_agent, _host, conn, _path), do: send(conn, 404, "")

  defp join(reversed), do: reversed |> Enum.reverse() |> Enum.join("/")

  defp manifests(agent, host, conn, repo, ref) do
    action = if conn.method == "PUT", do: "push", else: "pull"

    with :ok <- authorize(agent, host, conn, repo, action),
         :ok <- failure(agent, host, conn, :manifest) do
      case conn.method do
        "PUT" -> put_manifest_route(agent, host, conn, repo, ref)
        method when method in ["GET", "HEAD"] -> get_manifest(agent, host, conn, repo, ref)
        _ -> send(conn, 405, "")
      end
    end
  end

  defp get_manifest(agent, host, conn, repo, ref) do
    registry = state(agent, host)

    case get_in(registry, [:manifests, repo, ref]) do
      nil ->
        send(conn, 404, error("MANIFEST_UNKNOWN", "manifest unknown"))

      {media_type, bytes} ->
        body = Map.get(registry.tamper, {repo, ref}, bytes)

        conn
        |> Plug.Conn.put_resp_header("content-type", media_type)
        |> Plug.Conn.put_resp_header("docker-content-digest", digest(bytes))
        |> send(200, if(conn.method == "HEAD", do: "", else: body))
    end
  end

  defp put_manifest_route(agent, host, conn, repo, ref) do
    bytes = Req.Test.raw_body(conn)
    blobs = blobs(agent, host, repo)
    json = Jason.decode!(bytes)
    wanted = [json["config"]["digest"] | Enum.map(json["layers"], & &1["digest"])]

    case Enum.reject(wanted, &Map.has_key?(blobs, &1)) do
      [] ->
        [media_type | _] = Plug.Conn.get_req_header(conn, "content-type")
        digest = put_manifest(agent, host, repo, media_type, bytes, [ref])

        conn
        |> Plug.Conn.put_resp_header("docker-content-digest", digest)
        |> Plug.Conn.put_resp_header("location", "/v2/#{repo}/manifests/#{digest}")
        |> send(201, "")

      [missing | _] ->
        send(conn, 400, error("MANIFEST_BLOB_UNKNOWN", "blob unknown to registry: #{missing}"))
    end
  end

  defp blobs_route(agent, host, conn, repo, digest) do
    with :ok <- authorize(agent, host, conn, repo, "pull"),
         :ok <- failure(agent, host, conn, :blob) do
      registry = state(agent, host)

      case get_in(registry, [:blobs, repo, digest]) do
        nil ->
          send(conn, 404, error("BLOB_UNKNOWN", "blob unknown to registry"))

        bytes when conn.method == "HEAD" ->
          conn
          |> Plug.Conn.put_resp_header("docker-content-digest", digest)
          |> Plug.Conn.put_resp_header("content-length", Integer.to_string(byte_size(bytes)))
          |> send(200, "")

        bytes ->
          if registry.cdn do
            conn
            |> Plug.Conn.put_resp_header("location", "https://cdn.#{host}/#{repo}/#{digest}")
            |> send(307, "")
          else
            send(conn, 200, Map.get(registry.tamper, {repo, digest}, bytes))
          end
      end
    end
  end

  defp cdn(agent, host, conn) do
    [digest | rev_repo] = conn.request_path |> Path.split() |> Enum.drop(1) |> Enum.reverse()
    repo = rev_repo |> Enum.reverse() |> Enum.join("/")
    registry = state(agent, host)

    case get_in(registry, [:blobs, repo, digest]) do
      nil -> send(conn, 404, "")
      bytes -> send(conn, 200, Map.get(registry.tamper, {repo, digest}, bytes))
    end
  end

  # As distribution does: a repository nothing was pushed to yet is NAME_UNKNOWN (404) to
  # whoever may read it, an anonymous client included.
  defp tags(agent, host, conn, repo) do
    with :ok <- authorize(agent, host, conn, repo, "pull") do
      case agent |> state(host) |> get_in([:manifests, repo]) do
        manifests when map_size(manifests) > 0 ->
          send(conn, 200, Jason.encode!(%{"name" => repo, "tags" => Map.keys(manifests)}))

        _ ->
          send(conn, 404, error("NAME_UNKNOWN", "repository name not known to registry"))
      end
    end
  end

  defp start_upload(agent, host, conn, repo) do
    with :ok <- authorize(agent, host, conn, repo, "push"),
         :ok <- failure(agent, host, conn, :upload) do
      uuid = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
      update(agent, host, &put_in(&1, [:uploads, uuid], repo))

      conn
      |> Plug.Conn.put_resp_header(
        "location",
        "/v2/#{repo}/blobs/uploads/#{uuid}?_state=s#{uuid}"
      )
      |> Plug.Conn.put_resp_header("docker-upload-uuid", uuid)
      |> send(202, "")
    end
  end

  defp finish_upload(agent, host, conn, repo, uuid) do
    with :ok <- authorize(agent, host, conn, repo, "push") do
      registry = state(agent, host)
      bytes = Req.Test.raw_body(conn)
      wanted = conn.query_params["digest"]

      cond do
        registry.uploads[uuid] != repo or conn.query_params["_state"] != "s" <> uuid ->
          send(conn, 404, error("BLOB_UPLOAD_UNKNOWN", "upload unknown"))

        digest(bytes) != wanted ->
          send(
            conn,
            400,
            error("DIGEST_INVALID", "provided digest did not match uploaded content")
          )

        true ->
          put_blob(agent, host, repo, bytes)
          update(agent, host, &update_in(&1, [:uploads], fn u -> Map.delete(u, uuid) end))

          conn
          |> Plug.Conn.put_resp_header("docker-content-digest", wanted)
          |> Plug.Conn.put_resp_header("location", "/v2/#{repo}/blobs/#{wanted}")
          |> send(201, "")
      end
    end
  end

  # -- auth --------------------------------------------------------------------------

  defp token(agent, host, conn) do
    registry = state(agent, host)

    with :ok <- failure(agent, host, conn, :token) do
      {repo, actions} = scope(conn.query_params["scope"])
      user = token_user(registry, conn)

      case granted(registry, user, actions) do
        :refused ->
          send(conn, 401, error("UNAUTHORIZED", "authentication required"))

        granted ->
          token = "tok-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
          grant = %{repo: repo, actions: granted, user: user}
          update(agent, host, &put_in(&1, [:tokens, token], grant))

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> send(200, Jason.encode!(%{"token" => token}))
      end
    end
  end

  defp scope(scope) do
    case String.split(scope || "", ":") do
      ["repository", repo, actions] -> {repo, String.split(actions, ",")}
      _ -> {nil, []}
    end
  end

  defp token_user(registry, conn) do
    case basic(conn) do
      {:ok, user, password} ->
        if Map.get(registry.users, user) == password, do: {:user, user}, else: :bad

      :none ->
        :anonymous
    end
  end

  # A wrong login is refused; an anonymous one gets pull alone, where the registry allows it.
  defp granted(_registry, {:user, _}, actions), do: actions

  defp granted(%{anonymous_pull: true}, :anonymous, actions),
    do: Enum.filter(actions, &(&1 == "pull"))

  defp granted(_registry, _user, _actions), do: :refused

  defp authorize(agent, host, conn, repo, action) do
    registry = state(agent, host)

    case {registry.auth, Plug.Conn.get_req_header(conn, "authorization")} do
      {:none, _} ->
        :ok

      {:bearer, ["Bearer " <> token]} ->
        case bearer_grant(registry.tokens[token], repo, action) do
          :ok -> :ok
          status -> challenge(conn, registry, host, repo, action, status)
        end

      {:bearer, _} ->
        challenge(conn, registry, host, repo, action, 401)

      {:basic, _} ->
        if match?({:user, _}, token_user(registry, conn)),
          do: :ok,
          else: basic_challenge(conn, host)
    end
  end

  # The ping (`action` nil) takes any live token; an API call wants its repository and action.
  defp bearer_grant(nil, _repo, _action), do: 401
  defp bearer_grant(%{}, _repo, nil), do: :ok

  defp bearer_grant(%{repo: repo, actions: actions}, repo, action),
    do: if(action in actions, do: :ok, else: 403)

  defp bearer_grant(%{}, _repo, _action), do: 401

  defp challenge(conn, registry, host, repo, action, status) do
    scope = if repo, do: ~s(,scope="repository:#{repo}:#{action}"), else: ""

    conn
    |> Plug.Conn.put_resp_header(
      "www-authenticate",
      ~s(Bearer realm="#{registry.realm}",service="#{host}") <> scope
    )
    |> send(status, error(if(status == 401, do: "UNAUTHORIZED", else: "DENIED"), "access denied"))
    |> halted()
  end

  defp basic_challenge(conn, host) do
    conn
    |> Plug.Conn.put_resp_header("www-authenticate", ~s(Basic realm="#{host}"))
    |> send(401, error("UNAUTHORIZED", "authentication required"))
    |> halted()
  end

  defp basic(conn) do
    with ["Basic " <> encoded] <- Plug.Conn.get_req_header(conn, "authorization"),
         {:ok, decoded} <- Base.decode64(encoded),
         [user, password] <- String.split(decoded, ":", parts: 2) do
      {:ok, user, password}
    else
      _ -> :none
    end
  end

  defp failure(agent, host, conn, kind) do
    case state(agent, host).fail[{conn.method, kind}] do
      nil ->
        :ok

      {status, body, headers} ->
        auth = List.first(Plug.Conn.get_req_header(conn, "authorization")) || ""

        conn
        |> Plug.Conn.merge_resp_headers(headers)
        |> send(status, String.replace(body, "{{authorization}}", auth))
        |> halted()
    end
  end

  # A `with` that answered early returns the sent conn; let it fall through as the result.
  defp halted(conn), do: conn

  defp error(code, message),
    do: Jason.encode!(%{"errors" => [%{"code" => code, "message" => message}]})

  defp send(conn, status, body), do: Plug.Conn.send_resp(conn, status, body)

  defp state(agent, host), do: Agent.get(agent, &Map.fetch!(&1, host))
  defp update(agent, host, fun), do: Agent.update(agent, &Map.update!(&1, host, fun))
end
