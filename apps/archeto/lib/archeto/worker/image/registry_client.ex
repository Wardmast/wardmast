defmodule Archeto.Worker.Image.RegistryClient do
  @moduledoc """
  The OCI distribution API over HTTP alone (Req): what a pod-mode server, which has no
  podman, skopeo or buildah (bd-yprynn), reads the release worker base with and pushes
  its composed run image through (bd-iy285l, `Archeto.Worker.Image.Composer`).

  A session (`open/3`) is one repository on one registry. It pings `GET /v2/`, learns
  the registry's auth scheme from the 401 (none, Basic, or a Bearer token realm, as
  GHCR, GitLab and Docker Hub use) and fetches a token scoped to
  `repository:<path>:pull` or `:pull,push`. A token the registry stops honouring
  mid-session (an expiry during a long upload) is renewed once and the call retried.

  ## Credentials

  The login is read from the auth file `Archeto.Worker.Image.Registry.with_authfile/3`
  writes (`auths.<host>.auth`, a 0600 file in a 0700 directory that is removed when the
  callback returns), the file a podman push reads: nothing on argv, nothing in the
  environment. A host the file has no entry for gets an anonymous session. The login is
  sent only to the session's own registry (scheme, host and port must match the URL) and
  to the token realm it names, the realm only over TLS unless the registry is
  `insecure?`; a redirect target (a CDN serving a blob) never gets it, and neither does
  any other registry. The session struct keeps the login and the token out of `inspect`,
  and every error detail drawn from a response is scrubbed of the token and passed
  through the session's `:redact` function (`Registry.redact/2`) before it is returned.

  ## Integrity

  Content is addressed and checked: `manifest/2` by digest, `blob/3` and `download/4`
  hash what they receive and refuse a body that does not match its digest
  (`{:digest_mismatch, expected, actual}`) or its size (`{:size_mismatch, digest,
  expected, received}`); a body longer than its descriptor is cut off as soon as it
  overruns. `download/4` streams to a file and removes it on any error.

  ## Errors

  `{:unreachable, reason}` (transport), `{:denied, status}` (401/403), `:not_found`,
  `{:http_status, status, detail}` (the registry's error codes and messages, scrubbed),
  `{:authfile_unreadable, reason}`, `{:unwritable, reason}` (a download's file), plus the
  integrity errors above.

  Options (`open/3`): `:push` (ask for `pull,push`), `:authfile`, `:insecure?` (also try
  plain http, and do not verify TLS), `:redact` (`(String.t -> String.t)`), and
  `:req_options` (merged into every request; a `:plug` in tests).
  """

  @derive {Inspect, except: [:login, :token, :redact]}
  defstruct host: nil,
            path: nil,
            scheme: "https",
            insecure?: false,
            actions: "pull",
            login: nil,
            auth: :none,
            realm: nil,
            service: nil,
            token: nil,
            redact: nil,
            req_options: []

  @type t :: %__MODULE__{}
  @type error ::
          {:unreachable, term()}
          | {:denied, pos_integer()}
          | :not_found
          | {:http_status, pos_integer(), String.t()}
          | {:digest_mismatch, String.t(), String.t()}
          | {:size_mismatch, String.t(), non_neg_integer(), non_neg_integer()}
          | {:authfile_unreadable, term()}
          | {:unwritable, term()}

  @accept Enum.join(
            [
              "application/vnd.oci.image.index.v1+json",
              "application/vnd.docker.distribution.manifest.list.v2+json",
              "application/vnd.oci.image.manifest.v1+json",
              "application/vnd.docker.distribution.manifest.v2+json"
            ],
            ", "
          )
  @timeout_ms 30_000
  @transfer_timeout_ms 300_000
  @manifest_limit 4 * 1024 * 1024
  @error_limit 2_048
  @token_limit 65_536
  @chunk 1_048_576
  @max_hops 3
  @redirects [301, 302, 303, 307, 308]
  @digest_re ~r/\Asha256:[0-9a-f]{64}\z/

  # -- session ------------------------------------------------------------------------

  @doc "Open a session for the repository `path` on `host` (`host[:port]`)."
  @spec open(String.t(), String.t(), keyword()) :: {:ok, t()} | {:error, error()}
  def open(host, path, opts \\ []) do
    session = %__MODULE__{
      host: host,
      path: path,
      insecure?: Keyword.get(opts, :insecure?, false) == true,
      actions: if(Keyword.get(opts, :push, false), do: "pull,push", else: "pull"),
      redact: Keyword.get(opts, :redact, & &1),
      req_options: Keyword.get(opts, :req_options, [])
    }

    with {:ok, login} <- read_login(Keyword.get(opts, :authfile), host) do
      ping(%{session | login: login})
    end
  end

  # `auths.<host>.auth` is base64 `user:password` (the password may hold a colon).
  defp read_login(nil, _host), do: {:ok, nil}

  defp read_login(authfile, host) do
    with {:ok, body} <- File.read(authfile),
         {:ok, %{"auths" => %{} = auths}} <- Jason.decode(body) do
      {:ok, login(Map.get(auths, host))}
    else
      {:error, %Jason.DecodeError{}} -> {:error, {:authfile_unreadable, :invalid_json}}
      {:error, reason} -> {:error, {:authfile_unreadable, reason}}
      {:ok, _other} -> {:error, {:authfile_unreadable, :no_auths}}
    end
  end

  defp login(%{"auth" => encoded}) when is_binary(encoded) do
    with {:ok, decoded} <- Base.decode64(encoded),
         [user, password] when user != "" <- String.split(decoded, ":", parts: 2) do
      {user, password}
    else
      _ -> nil
    end
  end

  defp login(_entry), do: nil

  defp ping(session) do
    Enum.reduce_while(schemes(session), {:error, {:unreachable, :no_scheme}}, fn scheme, _ ->
      session = %{session | scheme: scheme}

      case send_request(session, :get, base_url(session) <> "/v2/", []) do
        {:ok, %Req.Response{status: 200}} -> {:halt, {:ok, %{session | auth: :none}}}
        {:ok, %Req.Response{status: 401} = resp} -> {:halt, authenticate(session, resp)}
        {:ok, resp} -> {:halt, {:error, status_error(session, resp, resp.body)}}
        {:error, reason} -> {:cont, {:error, {:unreachable, reason}}}
      end
    end)
  end

  defp authenticate(session, resp) do
    case challenge(resp) do
      {"bearer", %{"realm" => realm} = params} ->
        if http_url?(realm),
          do: fetch_token(%{session | realm: realm, service: params["service"]}),
          else: {:error, {:denied, 401}}

      {"basic", _params} when not is_nil(session.login) ->
        {:ok, %{session | auth: :basic}}

      _ ->
        {:error, {:denied, 401}}
    end
  end

  # `Bearer realm="…",service="…",scope="…"` -> {"bearer", %{"realm" => …}}
  defp challenge(resp) do
    header = resp |> Req.Response.get_header("www-authenticate") |> Enum.join(", ")

    case String.split(String.trim(header), " ", parts: 2) do
      [scheme, params] ->
        {String.downcase(scheme),
         ~r/(\w+)="([^"]*)"/ |> Regex.scan(params) |> Map.new(fn [_, k, v] -> {k, v} end)}

      [scheme] ->
        {String.downcase(scheme), %{}}
    end
  end

  defp fetch_token(session) do
    params =
      [scope: "repository:#{session.path}:#{session.actions}"] ++
        if(session.service, do: [service: session.service], else: [])

    token_opts = [params: params, headers: realm_login(session), body_limit: @token_limit]

    case send_request(session, :get, session.realm, token_opts) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        case token(body) do
          nil -> {:error, {:denied, 200}}
          token -> {:ok, %{session | auth: :bearer, token: token}}
        end

      {:ok, %Req.Response{status: status}} when status in [401, 403] ->
        {:error, {:denied, status}}

      {:ok, resp} ->
        {:error, status_error(session, resp, resp.body)}

      {:error, reason} ->
        {:error, {:unreachable, reason}}
    end
  end

  # `{"token": …}` (Docker Hub, GHCR) or `{"access_token": …}` (OAuth2-style realms).
  defp token(body) do
    with {:ok, %{} = json} <- Jason.decode(body),
         token when is_binary(token) and token != "" <- json["token"] || json["access_token"] do
      token
    else
      _ -> nil
    end
  end

  # The login goes to the token realm only over TLS (or to an `insecure?` registry).
  defp realm_login(%{login: {user, password}, realm: realm} = session) do
    if String.starts_with?(realm, "https://") or session.insecure?,
      do: [{"authorization", "Basic " <> Base.encode64(user <> ":" <> password)}],
      else: []
  end

  defp realm_login(_session), do: []

  # -- reads --------------------------------------------------------------------------

  @doc """
  The manifest `reference` (a tag or a digest) names: `%{body, digest, content_type}`.
  By digest, a body that does not hash to it is `{:error, {:digest_mismatch, …}}`.
  """
  @spec manifest(t(), String.t()) ::
          {:ok, %{body: binary(), digest: String.t(), content_type: String.t() | nil}}
          | {:error, error()}
  def manifest(session, reference) do
    url = api(session, "manifests/" <> reference)

    with {:ok, collected, resp} <-
           fetch(session, url, @manifest_limit, :memory, [{"accept", @accept}]) do
      body = IO.iodata_to_binary(collected.body)
      digest = "sha256:" <> hex(collected.sha)

      cond do
        collected.over? ->
          {:error, {:size_mismatch, reference, @manifest_limit, collected.n}}

        Regex.match?(@digest_re, reference) and digest != reference ->
          {:error, {:digest_mismatch, reference, digest}}

        true ->
          {:ok,
           %{
             body: body,
             digest: digest,
             content_type: List.first(Req.Response.get_header(resp, "content-type"))
           }}
      end
    end
  end

  @doc "The blob `digest` of `size` bytes, in memory (a config): checked against both."
  @spec blob(t(), String.t(), non_neg_integer()) :: {:ok, binary()} | {:error, error()}
  def blob(session, digest, size) do
    with {:ok, collected, _resp} <-
           fetch(session, api(session, "blobs/" <> digest), size, :memory),
         :ok <- verify(digest, size, collected) do
      {:ok, IO.iodata_to_binary(collected.body)}
    end
  end

  @doc "Stream the blob `digest` of `size` bytes to `path`, checked; on error `path` is removed."
  @spec download(t(), String.t(), non_neg_integer(), Path.t()) :: :ok | {:error, error()}
  def download(session, digest, size, path) do
    result =
      with :ok <- File.mkdir_p(Path.dirname(path)),
           {:ok, fd} <- :file.open(path, [:write, :binary, :raw]) do
        try do
          with {:ok, collected, _resp} <-
                 fetch(session, api(session, "blobs/" <> digest), size, {:file, fd}) do
            verify(digest, size, collected)
          end
        after
          :file.close(fd)
        end
      else
        # Only the mkdir and the open land here, and both fail with an atom (:enoent, …).
        {:error, reason} -> {:error, {:unwritable, reason}}
      end

    if result != :ok, do: File.rm(path)
    result
  end

  @doc "Whether the repository has the blob `digest` (`HEAD`)."
  @spec blob_exists?(t(), String.t()) :: {:ok, boolean()} | {:error, error()}
  def blob_exists?(session, digest) do
    case call(session, :head, api(session, "blobs/" <> digest), []) do
      {:ok, %Req.Response{status: 200}, _session} -> {:ok, true}
      {:ok, %Req.Response{status: status}, _session} when status in @redirects -> {:ok, true}
      {:ok, %Req.Response{status: 404}, _session} -> {:ok, false}
      {:ok, resp, session} -> {:error, status_error(session, resp, resp.body)}
      {:error, reason} -> {:error, reason}
    end
  end

  # -- writes -------------------------------------------------------------------------

  @doc """
  Upload a blob: `POST …/blobs/uploads/`, then one `PUT <location>?digest=` with the whole
  body, from memory (`{:binary, bytes}`) or streamed from a file (`{:file, path, size}`).
  The registry checks the digest.
  """
  @spec upload(t(), String.t(), {:binary, binary()} | {:file, Path.t(), non_neg_integer()}) ::
          :ok | {:error, error()}
  def upload(session, digest, source) do
    start = [headers: [{"content-length", "0"}]]

    with {:ok, resp, session} <- call(session, :post, api(session, "blobs/uploads/"), start),
         {:ok, location} <- upload_location(session, resp),
         {:ok, resp, session} <- call(session, :put, with_digest(location, digest), body(source)) do
      created(session, resp)
    end
  end

  defp upload_location(session, %Req.Response{status: 202} = resp) do
    case Req.Response.get_header(resp, "location") do
      [location | _] ->
        url = session |> base_url() |> URI.merge(location) |> URI.to_string()

        # Not to another host, nor down to plain http: the blob may be the private CLI layer.
        if same_origin?(session, url),
          do: {:ok, url},
          else:
            {:error,
             {:http_status, 202,
              "the registry named an upload location on another origin (#{origin(url)}); " <>
                "the blob is not sent there"}}

      [] ->
        {:error, {:http_status, 202, "the registry gave no upload location"}}
    end
  end

  defp upload_location(session, resp), do: {:error, status_error(session, resp, resp.body)}

  defp with_digest(location, digest) do
    location
    |> URI.parse()
    |> URI.append_query(URI.encode_query(%{"digest" => digest}))
    |> URI.to_string()
  end

  defp body({:binary, bytes}),
    do: [body: bytes, headers: [{"content-type", "application/octet-stream"}]]

  defp body({:file, path, size}),
    do: [
      body: File.stream!(path, @chunk),
      headers: [
        {"content-type", "application/octet-stream"},
        {"content-length", Integer.to_string(size)}
      ],
      receive_timeout: @transfer_timeout_ms
    ]

  @doc """
  Put `bytes` (a manifest of `media_type`) under `tag`: `{:ok, digest}`, the digest of
  `bytes`. A registry that reports another digest for them is
  `{:error, {:digest_mismatch, …}}`.
  """
  @spec put_manifest(t(), String.t(), String.t(), binary()) ::
          {:ok, String.t()} | {:error, error()}
  def put_manifest(session, tag, media_type, bytes) do
    digest = "sha256:" <> (:crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower))
    opts = [body: bytes, headers: [{"content-type", media_type}]]

    with {:ok, resp, session} <- call(session, :put, api(session, "manifests/" <> tag), opts),
         :ok <- created(session, resp) do
      case Req.Response.get_header(resp, "docker-content-digest") do
        [reported | _] when reported != digest -> {:error, {:digest_mismatch, digest, reported}}
        _ -> {:ok, digest}
      end
    end
  end

  defp created(_session, %Req.Response{status: status}) when status in 200..299, do: :ok
  defp created(session, resp), do: {:error, status_error(session, resp, resp.body)}

  # -- transport ----------------------------------------------------------------------

  # A GET whose body goes to `sink` (`:memory` or `{:file, fd}`), at most `limit` bytes,
  # hashed on the way. Redirects are followed here, at most `@max_hops`, so a credential
  # is attached per hop (`auth_headers/2`), never carried to another origin.
  defp fetch(session, url, limit, sink, headers \\ [], hops \\ @max_hops) do
    opts = [
      into: collector(limit, sink, error_limit(session)),
      headers: headers,
      receive_timeout: @transfer_timeout_ms
    ]

    case call(session, :get, url, opts) do
      {:ok, %Req.Response{status: status} = resp, session} when status in @redirects ->
        case {Req.Response.get_header(resp, "location"), hops} do
          {[_ | _], 0} ->
            {:error, {:http_status, status, "too many redirects"}}

          {[location | _], _} ->
            fetch(
              session,
              URI.to_string(URI.merge(url, location)),
              limit,
              sink,
              headers,
              hops - 1
            )

          {[], _} ->
            {:error, {:http_status, status, "a redirect without a location"}}
        end

      {:ok, %Req.Response{status: 200} = resp, _session} ->
        collected = collected(resp)

        if collected.failed,
          do: {:error, {:unwritable, collected.failed}},
          else: {:ok, collected, resp}

      {:ok, resp, session} ->
        {:error, status_error(session, resp, collected(resp).err)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp collector(limit, sink, error_limit) do
    fn {:data, data}, {req, resp} ->
      st = collected(resp)

      st =
        cond do
          resp.status != 200 ->
            %{st | err: head(st.err <> data, error_limit)}

          st.n + byte_size(data) > limit ->
            %{st | over?: true, n: st.n + byte_size(data)}

          true ->
            sink(st, sink, data)
        end

      resp = Req.Response.put_private(resp, :collected, st)
      if st.over? or st.failed, do: {:halt, {req, resp}}, else: {:cont, {req, resp}}
    end
  end

  defp sink(st, :memory, data),
    do: %{
      st
      | n: st.n + byte_size(data),
        sha: :crypto.hash_update(st.sha, data),
        body: [st.body, data]
    }

  defp sink(st, {:file, fd}, data) do
    case :file.write(fd, data) do
      :ok -> %{st | n: st.n + byte_size(data), sha: :crypto.hash_update(st.sha, data)}
      {:error, reason} -> %{st | failed: reason}
    end
  end

  defp collected(resp) do
    Req.Response.get_private(resp, :collected) ||
      %{n: 0, sha: :crypto.hash_init(:sha256), body: [], err: "", over?: false, failed: nil}
  end

  defp verify(digest, size, collected) do
    actual = "sha256:" <> hex(collected.sha)

    cond do
      collected.over? or collected.n != size ->
        {:error, {:size_mismatch, digest, size, collected.n}}

      actual != digest ->
        {:error, {:digest_mismatch, digest, actual}}

      true ->
        :ok
    end
  end

  # One API call with the session's credential. A 401 from the registry itself is answered
  # once from its challenge: a token session gets a new token (it expired, or the
  # registry wants another scope), and a session the ping let in without one (a registry
  # that challenges only on a repository) logs in. The session in use comes back with
  # the answer.
  defp call(session, method, url, opts, retried? \\ false) do
    headers = auth_headers(session, url) ++ Keyword.get(opts, :headers, [])

    renewable? =
      session.auth in [:none, :bearer] and not retried? and same_origin?(session, url)

    case send_request(session, method, url, Keyword.put(opts, :headers, headers)) do
      {:ok, %Req.Response{status: 401} = resp} when renewable? ->
        with {:ok, session} <- authenticate(session, resp),
             do: call(session, method, url, opts, true)

      {:ok, resp} ->
        {:ok, resp, session}

      {:error, reason} ->
        {:error, {:unreachable, reason}}
    end
  end

  defp auth_headers(session, url) do
    case {same_origin?(session, url), session.auth, session.login} do
      {true, :bearer, _} ->
        [{"authorization", "Bearer " <> session.token}]

      {true, :basic, {user, password}} ->
        [{"authorization", "Basic " <> Base.encode64(user <> ":" <> password)}]

      _ ->
        []
    end
  end

  defp same_origin?(session, url) do
    target = URI.parse(url)
    origin = URI.parse(base_url(session))
    {target.scheme, target.host, target.port} == {origin.scheme, origin.host, origin.port}
  end

  # Every request goes to an http(s) URL with a host (a realm or a Location the registry
  # named included): anything else is refused here, typed, rather than raised by the
  # adapter. A body not read through `fetch/6`'s collector is read up to `:body_limit`
  # (an error's text, a token), never whole. Not named `raw`: sobelow's XSS.Raw check reads
  # any call to a `raw` as `Phoenix.HTML.raw/1` and fails `mix audit` on it.
  defp send_request(session, method, url, extra) do
    if http_url?(url),
      do: request(session, method, url, extra),
      else: {:error, {:bad_url, origin(url)}}
  end

  defp request(session, method, url, extra) do
    {limit, extra} = Keyword.pop(extra, :body_limit, error_limit(session))
    extra = Keyword.put_new(extra, :into, bounded(limit))

    tls =
      if session.insecure? and String.starts_with?(url, "https://"),
        do: [transport_opts: [verify: :verify_none]],
        else: []

    [
      method: method,
      url: url,
      retry: false,
      redirect: false,
      # Digests are over the bytes as stored: never ask for, nor undo, a transfer encoding.
      compressed: false,
      raw: true,
      decode_body: false,
      receive_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms] ++ tls
    ]
    |> Keyword.merge(extra)
    |> Keyword.merge(session.req_options)
    |> Req.request()
    |> case do
      {:ok, resp} -> {:ok, resp}
      {:error, %Req.TransportError{reason: reason}} -> {:error, reason}
      {:error, exception} -> {:error, scrub(session, Exception.message(exception))}
    end
  end

  defp bounded(limit) do
    fn {:data, data}, {req, resp} ->
      body = resp.body <> data

      if byte_size(body) > limit,
        do: {:halt, {req, %{resp | body: head(body, limit)}}},
        else: {:cont, {req, %{resp | body: body}}}
    end
  end

  defp head(bytes, limit), do: binary_part(bytes, 0, min(limit, byte_size(bytes)))

  defp http_url?(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] ->
        is_binary(host) and host != ""

      _ ->
        false
    end
  end

  # `scheme://host:port`, what an error may name of a URL (no path, no query).
  defp origin(url) do
    uri = URI.parse(url)
    "#{uri.scheme}://#{uri.host}" <> if(uri.port, do: ":#{uri.port}", else: "")
  end

  defp schemes(%{insecure?: true}), do: ["https", "http"]
  defp schemes(_session), do: ["https"]

  defp base_url(session), do: "#{session.scheme}://#{session.host}"
  defp api(session, rest), do: "#{base_url(session)}/v2/#{session.path}/#{rest}"

  defp status_error(_session, %Req.Response{status: status}, _body) when status in [401, 403],
    do: {:denied, status}

  defp status_error(_session, %Req.Response{status: 404}, _body), do: :not_found

  defp status_error(session, %Req.Response{status: status}, body),
    do: {:http_status, status, detail(session, body)}

  # The registry's `{"errors":[{"code","message"}]}`, else the start of the body. Scrubbed
  # whole and only then cut, so no part of a secret is left at the cut (bd-iy285l).
  defp detail(session, body) when is_binary(body) do
    {text, max} =
      case Jason.decode(body) do
        {:ok, %{"errors" => [_ | _] = errors}} -> {Enum.map_join(errors, "; ", &entry/1), 500}
        _ -> {body, 300}
      end

    session |> scrub(text) |> String.slice(0, max)
  end

  defp detail(_session, _body), do: ""

  defp entry(%{} = error), do: Enum.map_join([error["code"], error["message"]], ": ", &plain/1)
  defp entry(other), do: plain(other)

  defp plain(text) when is_binary(text), do: text
  defp plain(nil), do: ""
  defp plain(other), do: inspect(other)

  # No token and no login back out of a response (as sent, JSON-escaped or form-encoded),
  # then the caller's redaction.
  defp scrub(session, text) do
    session
    |> secret_forms()
    |> Enum.reduce(text, &String.replace(&2, &1, "[REDACTED]"))
    |> session.redact.()
  end

  # An error body is read this far: the text shown, plus room for the longest secret to
  # be read whole, so one cut off where reading stopped still lies past what is shown.
  defp error_limit(session),
    do: @error_limit + Enum.max([0 | Enum.map(secret_forms(session), &byte_size/1)])

  defp secret_forms(session) do
    login =
      case session.login do
        {user, password} -> [password, Base.encode64(user <> ":" <> password)]
        nil -> []
      end

    [session.token | login]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.flat_map(&[&1, URI.encode_www_form(&1) | json_escaped(&1)])
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  defp json_escaped(secret) do
    case Jason.encode(secret) do
      {:ok, quoted} ->
        escaped = binary_part(quoted, 1, byte_size(quoted) - 2)
        [escaped, String.replace(escaped, "/", "\\/")]

      {:error, _} ->
        []
    end
  end

  defp hex(ctx), do: ctx |> :crypto.hash_final() |> Base.encode16(case: :lower)
end
