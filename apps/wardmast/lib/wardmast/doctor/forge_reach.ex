defmodule Wardmast.Doctor.ForgeReach do
  @moduledoc """
  `arb server doctor`: is each configured self-hosted forge host reachable with
  the configured CA bundle (BND-11)?

  Hosts come from workspace GitHub/GitLab tracker and merger configs whose
  `base_url` / `host` is set; public hosts are always skipped. The probe
  is an unauthenticated `HEAD`/`GET` of the base URL with
  `Wardmast.Forge.Trust.connect_options/0` (a per-config `ca_cacertfile` wins).
  Any HTTP status counts as reachable: the point is TLS + routing.
  """

  alias Wardmast.Forge.Trust

  @type entry :: %{
          url: String.t(),
          reachable: boolean(),
          detail: String.t()
        }

  @type report :: %{ca_bundle: String.t() | nil, ca_present: boolean(), hosts: [entry()]}

  @spec report() :: report()
  def report, do: report(configured_targets(), [])

  @spec report([String.t() | {String.t(), String.t() | nil}], keyword()) :: report()
  def report(targets, opts) do
    ca = Trust.ca_bundle()

    %{
      ca_bundle: ca,
      ca_present: is_nil(ca) or File.regular?(ca),
      hosts: targets |> Enum.map(&normalize/1) |> Enum.uniq() |> Enum.map(&probe(&1, opts))
    }
  end

  defp normalize({url, ca}), do: {url, ca}
  defp normalize(url) when is_binary(url), do: {url, nil}

  defp probe({url, ca}, opts) do
    # A per-config `ca_cacertfile` replaces the global bundle for that host.
    ca_opts =
      case ca do
        nil -> Trust.req_options()
        path -> [connect_options: [transport_opts: [cacertfile: path]]]
      end

    req =
      [url: url, method: :head, retry: false, receive_timeout: 10_000, redirect: false]
      |> Keyword.merge(ca_opts)
      |> Keyword.merge(Keyword.get(opts, :req_options, []))

    case Req.request(req) do
      {:ok, %Req.Response{status: status}} ->
        %{url: url, reachable: true, detail: "HTTP #{status}"}

      {:error, exception} ->
        %{url: url, reachable: false, detail: Exception.message(exception)}
    end
  end

  @doc "Base URLs of the self-hosted forges configured on workspaces."
  @spec configured_urls() :: [String.t()]
  def configured_urls, do: configured_targets() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

  @doc "`{base_url, per_config_ca_cacertfile | nil}` of each self-hosted forge configured."
  @spec configured_targets() :: [{String.t(), String.t() | nil}]
  def configured_targets do
    Wardmast.Repo.all(Wardmast.Tasks.Workspace)
    |> Enum.flat_map(&urls_for/1)
    |> Enum.reject(fn {url, _} -> public?(url) end)
    |> Enum.uniq()
  end

  defp urls_for(%{config: %{} = config}) do
    for section <- ["tracker", "merge"],
        get_in(config, [section, "strategy"]) in ["github", "gitlab"],
        %{} = raw <- [get_in(config, [section, "config"])],
        url = url_of(raw),
        is_binary(url),
        do: {url, ca_of(raw)}
  end

  defp urls_for(_), do: []

  defp ca_of(%{"ca_cacertfile" => path}) when is_binary(path) and path != "", do: path
  defp ca_of(_), do: nil

  defp url_of(raw) do
    cond do
      is_binary(raw["base_url"]) and raw["base_url"] != "" ->
        raw["base_url"] |> String.replace_suffix("/", "") |> String.replace_suffix("/api/v3", "")

      is_binary(raw["api_url"]) and raw["api_url"] != "" ->
        raw["api_url"] |> String.replace_suffix("/api/v4", "")

      is_binary(raw["host"]) and raw["host"] != "" ->
        "https://" <> raw["host"]

      true ->
        nil
    end
  end

  defp public?(url),
    do: URI.parse(url).host in ["api.github.com", "github.com", "gitlab.com"]
end
