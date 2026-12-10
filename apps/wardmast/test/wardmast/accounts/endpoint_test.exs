defmodule Wardmast.Accounts.EndpointTest do
  use Wardmast.DataCase, async: true

  alias Wardmast.Accounts
  alias Wardmast.Accounts.{Endpoint, ProviderAccount, ProviderCredential, Serializer}
  alias Wardmast.Tasks.Workspace

  describe "ProviderAccount endpoint_config persistence & validation" do
    test "defaults endpoint_config to %{} on create" do
      {:ok, account} =
        Accounts.create_account(%{
          "provider" => "claude",
          "slug" => "default-ep-#{System.unique_integer([:positive])}"
        })

      assert account.endpoint_config == %{}
      assert Endpoint.kind(account) == "anthropic_api"
      assert Endpoint.default?(account)
    end

    test "creates and serializes custom_base_url endpoint_config without exposing resolved secret" do
      System.put_env("TEST_CORP_CLAUDE_KEY", "super-secret-do-not-leak")
      on_exit(fn -> System.delete_env("TEST_CORP_CLAUDE_KEY") end)

      cfg = %{
        "kind" => "custom_base_url",
        "base_url" => "https://claude-gw.internal.corp:8443/anthropic",
        "model_map" => %{
          "default" => "corp-sonnet-4-6",
          "opus" => "corp-opus-4-6",
          "haiku" => "corp-haiku-4-5"
        },
        "credential_ref" => "env:TEST_CORP_CLAUDE_KEY",
        "credential_env_var" => "ANTHROPIC_AUTH_TOKEN"
      }

      {:ok, account} =
        Accounts.create_account(%{
          "provider" => "claude",
          "slug" => "corp-#{System.unique_integer([:positive])}",
          "endpoint_config" => cfg
        })

      assert account.endpoint_config["kind"] == "custom_base_url"

      assert account.endpoint_config["base_url"] ==
               "https://claude-gw.internal.corp:8443/anthropic"

      assert account.endpoint_config["credential_ref"] == "env:TEST_CORP_CLAUDE_KEY"
      assert account.endpoint_config["credential_env_var"] == "ANTHROPIC_AUTH_TOKEN"

      wire = Serializer.data(account, [])
      assert wire.endpoint_config == account.endpoint_config
      refute inspect(wire) =~ "super-secret-do-not-leak"
    end

    test "creates bedrock and vertex accounts" do
      {:ok, bedrock} =
        Accounts.create_account(%{
          "provider" => "claude",
          "slug" => "bedrock-#{System.unique_integer([:positive])}",
          "endpoint_config" => %{
            "kind" => "bedrock",
            "region" => "us-gov-west-1",
            "credential_ref" => "env:BEDROCK_BEARER_TOKEN",
            "model_map" => %{"sonnet" => "us-gov.anthropic.claude-sonnet-4-6-v1:0"}
          }
        })

      assert bedrock.endpoint_config["kind"] == "bedrock"
      assert bedrock.endpoint_config["region"] == "us-gov-west-1"

      {:ok, vertex} =
        Accounts.create_account(%{
          "provider" => "claude",
          "slug" => "vertex-#{System.unique_integer([:positive])}",
          "endpoint_config" => %{
            "kind" => "vertex",
            "region" => "us-east5",
            "project_id" => "gov-ai-prod-123"
          }
        })

      assert vertex.endpoint_config["kind"] == "vertex"
      assert vertex.endpoint_config["region"] == "us-east5"
      assert vertex.endpoint_config["project_id"] == "gov-ai-prod-123"
    end

    test "rejects literal secrets in credential_ref" do
      for bad_ref <- ["sk-ant-api03-secret", "bearer-raw-token", "env:", "secret:"] do
        assert {:error, _} =
                 Accounts.create_account(%{
                   "provider" => "claude",
                   "slug" => "bad-ref-#{System.unique_integer([:positive])}",
                   "endpoint_config" => %{
                     "kind" => "custom_base_url",
                     "base_url" => "https://proxy.corp.local",
                     "credential_ref" => bad_ref
                   }
                 })
      end
    end

    test "rejects invalid endpoint configurations and non-claude providers" do
      assert {:error, _} =
               Accounts.create_account(%{
                 "provider" => "codex",
                 "slug" => "codex-ep-#{System.unique_integer([:positive])}",
                 "endpoint_config" => %{
                   "kind" => "custom_base_url",
                   "base_url" => "https://openai.corp.local"
                 }
               })

      assert {:error, _} =
               Accounts.create_account(%{
                 "provider" => "claude",
                 "slug" => "missing-url-#{System.unique_integer([:positive])}",
                 "endpoint_config" => %{"kind" => "custom_base_url"}
               })

      assert {:error, _} =
               Accounts.create_account(%{
                 "provider" => "claude",
                 "slug" => "bad-url-#{System.unique_integer([:positive])}",
                 "endpoint_config" => %{
                   "kind" => "custom_base_url",
                   "base_url" => "ftp://not-http.example.com"
                 }
               })

      assert {:error, _} =
               Accounts.create_account(%{
                 "provider" => "claude",
                 "slug" => "missing-region-#{System.unique_integer([:positive])}",
                 "endpoint_config" => %{"kind" => "bedrock"}
               })

      assert {:error, _} =
               Accounts.create_account(%{
                 "provider" => "claude",
                 "slug" => "bad-env-var-#{System.unique_integer([:positive])}",
                 "endpoint_config" => %{
                   "kind" => "bedrock",
                   "region" => "us-east-1",
                   "credential_env_var" => "not_valid_env"
                 }
               })
    end

    test "edit_account patches, clears keys with nil, and validates merged state" do
      {:ok, account} =
        Accounts.create_account(%{
          "provider" => "claude",
          "slug" => "edit-ep-#{System.unique_integer([:positive])}",
          "endpoint_config" => %{
            "kind" => "bedrock",
            "region" => "us-east-1",
            "base_url" => "https://vpce-bedrock.internal.corp"
          }
        })

      {:ok, updated} =
        Accounts.edit_account(account.id, %{
          "endpoint_config" => %{"region" => "us-west-2", "base_url" => nil}
        })

      assert updated.endpoint_config["kind"] == "bedrock"
      assert updated.endpoint_config["region"] == "us-west-2"
      refute Map.has_key?(updated.endpoint_config, "base_url")

      # Clearing required region while kind stays bedrock fails
      assert {:error, _} =
               Accounts.edit_account(updated.id, %{
                 "endpoint_config" => %{"region" => nil}
               })

      # Switching back to anthropic_api with cleared region succeeds
      {:ok, reset} =
        Accounts.edit_account(updated.id, %{
          "endpoint_config" => %{"kind" => "anthropic_api", "region" => nil}
        })

      assert Endpoint.default?(reset)
    end
  end

  describe "Endpoint env, egress_infra, model mapping, credentials, and oauth classification" do
    test "egress_infra derives host:port for each endpoint mode and excludes api.anthropic.com when set" do
      assert Endpoint.egress_infra(nil) == ["api.anthropic.com:443"]

      default_acct = %ProviderAccount{provider: :claude, slug: "d", endpoint_config: %{}}
      assert Endpoint.egress_infra(default_acct) == ["api.anthropic.com:443"]

      custom = %ProviderAccount{
        provider: :claude,
        slug: "c",
        endpoint_config: %{
          "kind" => "custom_base_url",
          "base_url" => "https://llm.corp.example:8443/v1"
        }
      }

      assert Endpoint.egress_infra(custom) == ["llm.corp.example:8443"]

      custom_http = %ProviderAccount{
        provider: :claude,
        slug: "ch",
        endpoint_config: %{
          "kind" => "custom_base_url",
          "base_url" => "http://llm-proxy.local/anthropic"
        }
      }

      assert Endpoint.egress_infra(custom_http) == ["llm-proxy.local:80"]

      bedrock = %ProviderAccount{
        provider: :claude,
        slug: "b",
        endpoint_config: %{"kind" => "bedrock", "region" => "us-gov-west-1"}
      }

      assert Endpoint.egress_infra(bedrock) == ["bedrock-runtime.us-gov-west-1.amazonaws.com:443"]

      bedrock_vpce = %ProviderAccount{
        provider: :claude,
        slug: "bv",
        endpoint_config: %{
          "kind" => "bedrock",
          "region" => "us-east-1",
          "base_url" => "https://vpce-123.bedrock-runtime.us-east-1.vpce.amazonaws.com"
        }
      }

      assert Endpoint.egress_infra(bedrock_vpce) == [
               "vpce-123.bedrock-runtime.us-east-1.vpce.amazonaws.com:443"
             ]

      vertex_reg = %ProviderAccount{
        provider: :claude,
        slug: "vr",
        endpoint_config: %{"kind" => "vertex", "region" => "us-east5", "project_id" => "p1"}
      }

      assert Endpoint.egress_infra(vertex_reg) == [
               "us-east5-aiplatform.googleapis.com:443",
               "oauth2.googleapis.com:443",
               "www.googleapis.com:443"
             ]

      vertex_global = %ProviderAccount{
        provider: :claude,
        slug: "vg",
        endpoint_config: %{"kind" => "vertex", "region" => "global", "project_id" => "p1"}
      }

      assert Endpoint.egress_infra(vertex_global) == [
               "aiplatform.googleapis.com:443",
               "oauth2.googleapis.com:443",
               "www.googleapis.com:443"
             ]

      vertex_custom_url = %ProviderAccount{
        provider: :claude,
        slug: "vc",
        endpoint_config: %{
          "kind" => "vertex",
          "region" => "us-east5",
          "base_url" => "https://vertex-gw.corp.internal"
        }
      }

      assert Endpoint.egress_infra(vertex_custom_url) == ["vertex-gw.corp.internal:443"]
    end

    test "config_env emits CLI env vars and model_map env vars for each mode" do
      custom = %ProviderAccount{
        provider: :claude,
        slug: "c",
        endpoint_config: %{
          "kind" => "custom_base_url",
          "base_url" => "https://gw.corp.net/claude",
          "model_map" => %{
            "default" => "corp-default",
            "opus" => "corp-opus",
            "sonnet" => "corp-sonnet",
            "haiku" => "corp-haiku"
          }
        }
      }

      assert Map.new(Endpoint.config_env(custom)) == %{
               "ANTHROPIC_BASE_URL" => "https://gw.corp.net/claude",
               "ANTHROPIC_MODEL" => "corp-default",
               "ANTHROPIC_SMALL_FAST_MODEL" => "corp-haiku",
               "ANTHROPIC_DEFAULT_OPUS_MODEL" => "corp-opus",
               "ANTHROPIC_DEFAULT_SONNET_MODEL" => "corp-sonnet",
               "ANTHROPIC_DEFAULT_HAIKU_MODEL" => "corp-haiku"
             }

      bedrock = %ProviderAccount{
        provider: :claude,
        slug: "b",
        endpoint_config: %{
          "kind" => "bedrock",
          "region" => "us-gov-west-1",
          "base_url" => "https://bedrock-gw.gov"
        }
      }

      assert Map.new(Endpoint.config_env(bedrock)) == %{
               "CLAUDE_CODE_USE_BEDROCK" => "1",
               "AWS_REGION" => "us-gov-west-1",
               "ANTHROPIC_BEDROCK_BASE_URL" => "https://bedrock-gw.gov"
             }

      vertex = %ProviderAccount{
        provider: :claude,
        slug: "v",
        endpoint_config: %{
          "kind" => "vertex",
          "region" => "us-east5",
          "project_id" => "gcp-proj"
        }
      }

      assert Map.new(Endpoint.config_env(vertex)) == %{
               "CLAUDE_CODE_USE_VERTEX" => "1",
               "CLOUD_ML_REGION" => "us-east5",
               "ANTHROPIC_VERTEX_PROJECT_ID" => "gcp-proj"
             }
    end

    test "credential_env resolves env: and secret: pointers" do
      System.put_env("BEDROCK_TEST_KEY", "bedrock-secret-token")
      on_exit(fn -> System.delete_env("BEDROCK_TEST_KEY") end)

      bedrock = %ProviderAccount{
        provider: :claude,
        slug: "b",
        endpoint_config: %{
          "kind" => "bedrock",
          "region" => "us-east-1",
          "credential_ref" => "env:BEDROCK_TEST_KEY"
        }
      }

      assert {:ok, [{"AWS_BEARER_TOKEN_BEDROCK", "bedrock-secret-token"}]} =
               Endpoint.credential_env(bedrock)

      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "ws-ep-sec-#{System.unique_integer([:positive])}",
          secrets: %{"corp_claude_key" => "ws-secret-val"}
        })

      custom = %ProviderAccount{
        provider: :claude,
        slug: "c",
        endpoint_config: %{
          "kind" => "custom_base_url",
          "base_url" => "https://proxy.corp",
          "credential_ref" => "secret:corp_claude_key"
        }
      }

      assert {:ok, [{"ANTHROPIC_API_KEY", "ws-secret-val"}]} =
               Endpoint.credential_env(custom, workspace: ws)

      # Direct %Workspace{} or workspace_id string targets (Checks / ClaudeInvoker) also resolve secret:
      {:ok, persisted} =
        Accounts.create_account(%{
          "provider" => "claude",
          "slug" => "sec-target-#{System.unique_integer([:positive])}",
          "endpoint_config" => %{
            "kind" => "custom_base_url",
            "base_url" => "https://proxy.corp",
            "credential_ref" => "secret:corp_claude_key",
            "credential_env_var" => "CORP_GATEWAY_KEY"
          }
        })

      {:ok, _} = Accounts.attach_workspace(ws.id, :claude, persisted.id)

      assert {:ok, [{"CORP_GATEWAY_KEY", "ws-secret-val"}]} = Endpoint.credential_env(ws)
      assert {:ok, [{"CORP_GATEWAY_KEY", "ws-secret-val"}]} = Endpoint.credential_env(ws.id)
      assert Map.new(Endpoint.spawn_env(ws))["CORP_GATEWAY_KEY"] == "ws-secret-val"
      assert Map.new(Endpoint.spawn_env(ws.id))["CORP_GATEWAY_KEY"] == "ws-secret-val"
      assert "CORP_GATEWAY_KEY" in Endpoint.configured_credential_env_vars()
    end

    test "map_model translates tier/family/explicit names" do
      acct = %ProviderAccount{
        provider: :claude,
        slug: "b",
        endpoint_config: %{
          "kind" => "bedrock",
          "region" => "us-east-1",
          "model_map" => %{
            "sonnet" => "anthropic.claude-sonnet-4-6-v1:0",
            "claude-opus-4-6" => "anthropic.claude-opus-4-6-v1:0"
          }
        }
      }

      assert Endpoint.map_model(acct, "sonnet") == "anthropic.claude-sonnet-4-6-v1:0"
      assert Endpoint.map_model(acct, "claude-sonnet-4-6") == "anthropic.claude-sonnet-4-6-v1:0"
      assert Endpoint.map_model(acct, "claude-opus-4-6") == "anthropic.claude-opus-4-6-v1:0"
      assert Endpoint.map_model(acct, "claude-haiku-4-5") == "claude-haiku-4-5"
    end

    test "oauth_account? returns false for non-anthropic_api endpoints and api_key-only accounts" do
      {:ok, default_acct} =
        Accounts.create_account(%{
          "provider" => "claude",
          "slug" => "oauth-def-#{System.unique_integer([:positive])}"
        })

      assert Endpoint.oauth_account?(default_acct.id)

      {:ok, bedrock_acct} =
        Accounts.create_account(%{
          "provider" => "claude",
          "slug" => "bedrock-non-oauth-#{System.unique_integer([:positive])}",
          "endpoint_config" => %{"kind" => "bedrock", "region" => "us-east-1"}
        })

      refute Endpoint.oauth_account?(bedrock_acct.id)

      {:ok, api_only_acct} =
        Accounts.create_account(%{
          "provider" => "claude",
          "slug" => "api-only-#{System.unique_integer([:positive])}"
        })

      Ash.create!(ProviderCredential, %{
        provider_account_id: api_only_acct.id,
        kind: :api_key,
        env_var: "ANTHROPIC_API_KEY",
        fingerprint: "fp-api-only",
        secret: "sk-ant-api03-test"
      })

      refute Endpoint.oauth_account?(api_only_acct.id)
    end

    test "doctor_report/2 rescues Ash failures and returns []" do
      assert Endpoint.doctor_report(nil, read_workspaces: fn -> raise "ash read failed" end) ==
               []
    end
  end
end
