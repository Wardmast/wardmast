defmodule Wardmast.BoundaryDeploymentDocTest do
  use ExUnit.Case, async: true

  # docs/boundary-deployment.md names settings an ISSO will configure. Each must
  # still be referenced by source code, so the guide cannot drift from the code.
  @doc_path Path.expand("../../../../docs/boundary-deployment.md", __DIR__)
  @apps_root Path.expand("../../..", __DIR__)
  @config_root Path.expand("../../../../config", __DIR__)

  @env_vars ~w(
    WARDMAST_BOUNDARY_MODE WARDMAST_INTERNAL_REGISTRY WARDMAST_UPDATE_FEED
    WARDMAST_GITHUB_API WARDMAST_NPM_REGISTRY WARDMAST_UPDATE_CHECK
    WARDMAST_SESSION_IDLE_TIMEOUT WARDMAST_SESSION_MAX_AGE
    WARDMAST_AUTH_LOCKOUT_MAX_ATTEMPTS WARDMAST_AUTH_LOCKOUT_WINDOW
    WARDMAST_AUTH_LOCKOUT_DURATION WARDMAST_LOGIN_BANNER
    WARDMAST_TOKEN_DEFAULT_TTL WARDMAST_DASHBOARD_TRUST_LOOPBACK
    WARDMAST_DASHBOARD_TAILSCALE_LOGINS WARDMAST_FIPS WARDMAST_BRIDGE_TLS12_ONLY
    WARDMAST_CLOAK_KEY WARDMAST_CLOAK_KEY_GENERATION WARDMAST_DB_KEY
    WARDMAST_DB_VOLUME_ENCRYPTED WARDMAST_OUTPUT_LOG_ROOT WARDMAST_FORGE_CA_BUNDLE
  )

  @settings ~w(boundary_mode boundary.registry_prefix)

  setup_all do
    sources =
      for root <- [@apps_root, @config_root],
          file <- Path.wildcard(Path.join(root, "**/*.{ex,exs}")),
          not String.contains?(file, ["/test/", "/deps/", "/_build/"]),
          do: File.read!(file)

    {:ok, doc: File.read!(@doc_path), code: Enum.join(sources, "\n")}
  end

  test "every environment variable the guide names exists in code", %{doc: doc, code: code} do
    for var <- @env_vars do
      assert doc =~ var, "#{var} is not mentioned in the guide"
      assert code =~ var, "#{var} is named by the guide but absent from the code"
    end
  end

  test "every installation setting the guide names exists in the settings registry", %{
    doc: doc,
    code: code
  } do
    for key <- @settings do
      assert doc =~ key
      assert code =~ ~s(key: "#{key}")
    end
  end

  test "the guide has a Mermaid diagram and makes no FedRAMP status claim", %{doc: doc} do
    assert doc =~ "```mermaid"
    assert doc =~ "marketplace.fedramp.gov"
    refute doc =~ ~r/FedRAMP[- ](authorized|compliant|approved|moderate|high)/i
  end
end
