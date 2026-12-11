defmodule WardmastCli.BoundaryCheck do
  @moduledoc """
  CLI-side boundary-mode guard (`WARDMAST_BOUNDARY_MODE`) for commands that
  fetch release artifacts from GitHub unless pointed at an internal mirror.
  """

  @truthy ~w(1 true TRUE True yes on)
  @public_github_hosts ~w(
    github.com
    api.github.com
    raw.githubusercontent.com
    objects.githubusercontent.com
    release-assets.githubusercontent.com
    codeload.github.com
  )

  @doc "True when `WARDMAST_BOUNDARY_MODE` (or `ARB_BOUNDARY_MODE`) is enabled."
  @spec enabled?() :: boolean()
  def enabled? do
    Wardmast.Env.get("WARDMAST_BOUNDARY_MODE") in @truthy
  end

  @doc "Resolve the configured GitHub API base URL (`WARDMAST_GITHUB_API` / `ARB_GITHUB_API`)."
  @spec github_api(String.t()) :: String.t()
  def github_api(default \\ "https://api.github.com") do
    case Wardmast.Env.get("WARDMAST_GITHUB_API") do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> default
    end
  end

  @doc "Return `:ok` unless boundary mode is active and `url` targets public GitHub."
  @spec check_url(String.t()) :: :ok | {:error, String.t()}
  def check_url(url) when is_binary(url) do
    if enabled?() do
      case URI.parse(String.trim(url)) do
        %URI{host: host} when is_binary(host) and host != "" ->
          if String.downcase(host) in @public_github_hosts do
            {:error,
             "download from public GitHub (#{host}) is refused in boundary mode " <>
               "(set WARDMAST_GITHUB_API or WARDMAST_UPDATE_FEED to an internal mirror)"}
          else
            :ok
          end

        _ ->
          {:error, "refused invalid download URL in boundary mode"}
      end
    else
      :ok
    end
  end
end
