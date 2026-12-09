defmodule Wardmast.Tasks.WorkspaceSecretsTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Tasks.Workspace

  describe "create with secrets" do
    test "stores secrets encrypted and decrypts them on read" do
      assert {:ok, ws} =
               Ash.create(Workspace, %{
                 name: "sec-create",
                 secrets: %{"tracker_token" => "sct_rw_plain"}
               })

      # The decrypt helper round-trips the plaintext...
      assert Workspace.secrets_map(ws) == %{"tracker_token" => "sct_rw_plain"}

      # ...but the stored column holds ciphertext, never the plaintext token.
      assert is_binary(ws.encrypted_secrets)
      refute ws.encrypted_secrets =~ "sct_rw_plain"

      # Re-reading from the DB decrypts the same value.
      assert {:ok, reloaded} = Ash.get(Workspace, ws.id)
      assert Workspace.secrets_map(reloaded) == %{"tracker_token" => "sct_rw_plain"}
    end

    test "omitting secrets leaves the column nil" do
      assert {:ok, ws} = Ash.create(Workspace, %{name: "sec-none"})
      assert ws.encrypted_secrets == nil
      assert Workspace.secrets_map(ws) == %{}
    end

    test "rejects non-string secret values" do
      assert {:error, %Ash.Error.Invalid{}} =
               Ash.create(Workspace, %{name: "sec-bad", secrets: %{"k" => 123}})
    end

    test "marks secrets and worker_env arguments sensitive and redacts them on validation failure" do
      for action_name <- [:create, :update],
          arg_name <- [:secrets, :worker_env] do
        arg =
          Workspace
          |> Ash.Resource.Info.action(action_name)
          |> Map.fetch!(:arguments)
          |> Enum.find(&(&1.name == arg_name))

        assert arg.sensitive?,
               "Workspace.#{action_name} argument #{arg_name} must be sensitive? true"
      end

      changeset =
        Ash.Changeset.for_create(Workspace, :create, %{
          name: "",
          secrets: %{"tracker_token" => "sentinel-secret-plaintext"},
          worker_env: %{"API_KEY" => %{"value" => "sentinel-worker-env-plaintext"}}
        })

      refute inspect(changeset) =~ "sentinel-secret-plaintext"
      refute inspect(changeset) =~ "sentinel-worker-env-plaintext"

      assert {:error, err} = Ash.create(changeset)
      refute inspect(err) =~ "sentinel-secret-plaintext"
      refute inspect(err) =~ "sentinel-worker-env-plaintext"
    end
  end

  describe "update merge-patch semantics" do
    setup do
      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "sec-update",
          secrets: %{"a" => "1", "b" => "2"}
        })

      %{ws: ws}
    end

    test "setting a new key preserves existing keys", %{ws: ws} do
      assert {:ok, updated} = Ash.update(ws, %{secrets: %{"c" => "3"}})
      assert Workspace.secrets_map(updated) == %{"a" => "1", "b" => "2", "c" => "3"}
    end

    test "overwriting a key updates only that key", %{ws: ws} do
      assert {:ok, updated} = Ash.update(ws, %{secrets: %{"a" => "99"}})
      assert Workspace.secrets_map(updated) == %{"a" => "99", "b" => "2"}
    end

    test "a null value removes the key, leaving siblings", %{ws: ws} do
      assert {:ok, updated} = Ash.update(ws, %{secrets: %{"a" => nil}})
      assert Workspace.secrets_map(updated) == %{"b" => "2"}
    end

    test "omitting the secrets argument leaves all secrets untouched", %{ws: ws} do
      assert {:ok, updated} = Ash.update(ws, %{description: "touch something else"})
      assert Workspace.secrets_map(updated) == %{"a" => "1", "b" => "2"}
      assert updated.description == "touch something else"
    end

    test "an explicit null secrets argument is a no-op", %{ws: ws} do
      assert {:ok, updated} = Ash.update(ws, %{secrets: nil})
      assert Workspace.secrets_map(updated) == %{"a" => "1", "b" => "2"}
    end
  end

  describe "credentials_ref \"secret:\" resolution" do
    test "resolve_for_workspace decrypts a secret: ref from a loaded workspace" do
      alias Wardmast.Agents.CredentialsRef

      {:ok, ws} =
        Ash.create(Workspace, %{name: "sec-rfw", secrets: %{"tracker_token" => "sct_rfw"}})

      assert {:ok, "sct_rfw"} = CredentialsRef.resolve_for_workspace("secret:tracker_token", ws)
      assert {:secret_not_found, "nope"} = CredentialsRef.resolve_for_workspace("secret:nope", ws)
    end

    test "a tracker adapter resolves a secret: ref from the workspace" do
      alias Wardmast.Trackers.Shortcut.Config

      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "sec-shortcut",
          secrets: %{"tracker_token" => "sct_from_db"},
          config: %{
            "tracker" => %{
              "type" => "shortcut",
              "config" => %{"credentials_ref" => "secret:tracker_token"}
            }
          }
        })

      Config.put_active(ws)
      assert {:ok, %{token: "sct_from_db"}} = Config.resolve()
    after
      Wardmast.Trackers.Shortcut.Config.clear()
    end

    test "a missing secret surfaces as config_missing" do
      alias Wardmast.Trackers.Shortcut.Config

      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "sec-shortcut-missing",
          config: %{
            "tracker" => %{
              "type" => "shortcut",
              "config" => %{"credentials_ref" => "secret:nope"}
            }
          }
        })

      Config.put_active(ws)
      assert {:error, %{kind: :config_missing, message: msg}} = Config.resolve()
      assert msg =~ "secret"
    after
      Wardmast.Trackers.Shortcut.Config.clear()
    end

    test "a tracker adapter resolves an aws-sm: ref through the secret manager" do
      alias Wardmast.Trackers.Shortcut.Config

      stub = Wardmast.Tasks.WorkspaceSecretsTest.AwsSm
      prev = Application.get_env(:wardmast, Wardmast.SecretRefs.External)

      Application.put_env(:wardmast, Wardmast.SecretRefs.External,
        req_options: [plug: {Req.Test, stub}, retry: false]
      )

      aws_env = %{
        "AWS_ACCESS_KEY_ID" => "AKIDEXAMPLE",
        "AWS_SECRET_ACCESS_KEY" => "secretexample",
        "AWS_REGION" => "us-east-1"
      }

      saved = Map.new(aws_env, fn {k, _} -> {k, System.get_env(k)} end)
      Enum.each(aws_env, fn {k, v} -> System.put_env(k, v) end)
      Wardmast.SecretRefs.Cache.clear()

      Req.Test.stub(stub, fn conn ->
        Req.Test.json(conn, %{"SecretString" => ~s({"token":"sct_from_aws_sm"})})
      end)

      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "sec-aws-sm",
          config: %{
            "tracker" => %{
              "type" => "shortcut",
              "config" => %{"credentials_ref" => "aws-sm:prod/shortcut#token"}
            }
          }
        })

      Config.put_active(ws)
      assert {:ok, %{token: "sct_from_aws_sm"}} = Config.resolve()

      # The pointer is what the workspace stores; the value is never persisted
      # or serialised, and stays in the redaction set while cached.
      assert ws.config["tracker"]["config"]["credentials_ref"] == "aws-sm:prod/shortcut#token"
      refute inspect(ws.config) =~ "sct_from_aws_sm"
      assert Wardmast.Redaction.redact("t=sct_from_aws_sm", []) == "t=[REDACTED]"

      on_exit(fn ->
        Wardmast.SecretRefs.Cache.clear()

        Enum.each(saved, fn {k, v} ->
          if v, do: System.put_env(k, v), else: System.delete_env(k)
        end)

        if prev,
          do: Application.put_env(:wardmast, Wardmast.SecretRefs.External, prev),
          else: Application.delete_env(:wardmast, Wardmast.SecretRefs.External)
      end)
    after
      Wardmast.Trackers.Shortcut.Config.clear()
    end

    test "an unreachable aws-sm: ref surfaces as config_missing naming the pointer, not a value" do
      alias Wardmast.Trackers.Shortcut.Config

      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "sec-file-missing",
          config: %{
            "tracker" => %{
              "type" => "shortcut",
              "config" => %{"credentials_ref" => "file:/nonexistent/shortcut-token"}
            }
          }
        })

      Config.put_active(ws)
      assert {:error, %{kind: :config_missing, message: msg}} = Config.resolve()
      assert msg =~ "file:/nonexistent/shortcut-token"
    after
      Wardmast.Trackers.Shortcut.Config.clear()
    end

    test "env: refs continue to work unchanged" do
      alias Wardmast.Trackers.Shortcut.Config

      System.put_env("WARDMAST_SECRETS_ENV_TEST", "from_env")

      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "sec-env",
          config: %{
            "tracker" => %{
              "type" => "shortcut",
              "config" => %{"credentials_ref" => "env:WARDMAST_SECRETS_ENV_TEST"}
            }
          }
        })

      Config.put_active(ws)
      assert {:ok, %{token: "from_env"}} = Config.resolve()
    after
      System.delete_env("WARDMAST_SECRETS_ENV_TEST")
      Wardmast.Trackers.Shortcut.Config.clear()
    end
  end
end
