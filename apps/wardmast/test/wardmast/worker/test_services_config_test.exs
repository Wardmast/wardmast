defmodule Wardmast.Worker.TestServicesConfigTest do
  @moduledoc """
  bd-4cjf9b: `worker.repos.<repo>.test_services`, the one repo setting that drives the
  per-run test services wherever the run lands: the podman pod
  (`TestServices.start/1`), a machine node's pod and a cluster pod's native sidecars
  (`NodeAgent.K8s.PodSpec`).
  """
  use ExUnit.Case, async: true

  alias Wardmast.Worker.TestServices

  defp workspace(worker), do: %{config: %{"worker" => worker}}

  describe "parse_config/1" do
    test "postgres:16 and minio are the presets, pinned" do
      assert {:ok, [{:postgres, [version: 16]}, :s3]} =
               TestServices.parse_config(["postgres:16", "minio"])

      assert {:ok, [:postgres, :s3]} = TestServices.parse_config(["postgres", "s3"])
    end

    test "map entries carry the preset's options" do
      assert {:ok, [{:postgres, [version: 15, database: "tonic_test"]}, {:s3, [image: "x/y:1"]}]} =
               TestServices.parse_config([
                 %{"preset" => "postgres", "version" => 15, "database" => "tonic_test"},
                 %{"preset" => "minio", "image" => "x/y:1"}
               ])
    end

    test "an empty list is valid (it switches a built-in default off)" do
      assert {:ok, []} = TestServices.parse_config([])
    end

    test "unknown services, bad versions and non-lists are refused" do
      assert {:error, {:bad_test_service, "mysql:8"}} = TestServices.parse_config(["mysql:8"])

      assert {:error, {:bad_test_service, "postgres:1;2"}} =
               TestServices.parse_config(["postgres:1;2"])

      assert {:error, {:bad_test_service, 5}} = TestServices.parse_config([5])
      assert {:error, :not_a_list} = TestServices.parse_config("postgres")

      assert {:error, {:bad_test_service, %{"preset" => "postgres", "database" => "a b"}}} =
               TestServices.parse_config([%{"preset" => "postgres", "database" => "a b"}])
    end

    test "a duplicate preset is refused" do
      assert {:error, {:duplicate_service, "postgres"}} =
               TestServices.parse_config(["postgres:15", "postgres:16"])
    end
  end

  describe "terms_for/2" do
    test "worker.repos.<repo>.test_services is what the repo runs against" do
      ws = workspace(%{"repos" => %{"tonic" => %{"test_services" => ["postgres:16", "minio"]}}})

      assert {:ok, [{:postgres, [version: 16]}, :s3]} = TestServices.terms_for(ws, "tonic")
    end

    test "a workspace-level worker.test_services applies to every repo; the repo's wins" do
      ws =
        workspace(%{
          "test_services" => ["postgres:14"],
          "repos" => %{"tonic" => %{"test_services" => ["postgres:16"]}}
        })

      assert {:ok, [{:postgres, [version: 16]}]} = TestServices.terms_for(ws, "tonic")
      assert {:ok, [{:postgres, [version: 14]}]} = TestServices.terms_for(ws, "other")
    end

    test "an empty repo list switches the built-in tonic default off" do
      ws = workspace(%{"repos" => %{"tonic" => %{"test_services" => []}}})
      assert {:ok, []} = TestServices.terms_for(ws, "tonic")
    end

    test "with no config the built-in per-repo defaults apply, else none" do
      assert {:ok, [{:postgres, _}, :s3]} = TestServices.terms_for(workspace(%{}), "tonic")
      assert {:ok, []} = TestServices.terms_for(workspace(%{}), "other")
      assert {:ok, []} = TestServices.terms_for(nil, nil)
    end

    test "a malformed entry is an error, not a silent default" do
      ws = workspace(%{"repos" => %{"tonic" => %{"test_services" => ["mysql"]}}})
      assert {:error, {:bad_test_service, "mysql"}} = TestServices.terms_for(ws, "tonic")
    end

    test "the terms resolve to the same services the podman backend starts" do
      ws = workspace(%{"repos" => %{"x" => %{"test_services" => ["postgres:16", "minio"]}}})
      {:ok, terms} = TestServices.terms_for(ws, "x")
      {:ok, [pg, s3]} = TestServices.resolve(terms)

      assert pg.image == "docker.io/library/postgres:16-alpine"

      assert {"DATABASE_URL", "postgres://postgres:postgres@127.0.0.1:5432/app_test"} in pg.worker_env

      assert {"S3_ENDPOINT", "http://127.0.0.1:9000"} in s3.worker_env
    end
  end

  describe "kinds/1 and presets/0" do
    test "kinds name the presets a term list needs; a custom service is `custom`" do
      assert ["postgres", "s3"] = TestServices.kinds([{:postgres, [version: 16]}, :s3])
      assert ["custom"] = TestServices.kinds([%{name: "redis", image: "redis:7"}])
      assert [] = TestServices.kinds([])
    end

    test "presets/0 is what an agent advertises as caps.test_services" do
      assert ["postgres", "s3"] = TestServices.presets()
    end
  end

  describe "declared_kinds/2" do
    test "the kinds a repo's run needs, [] when none or malformed" do
      ws = workspace(%{"repos" => %{"x" => %{"test_services" => ["postgres:16", "minio"]}}})
      assert ["postgres", "s3"] = TestServices.declared_kinds(ws, "x")
      assert [] = TestServices.declared_kinds(ws, "y")
    end
  end
end
