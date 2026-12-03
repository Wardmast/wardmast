defmodule Wardmast.Mergers.GitlabCancelingPipelineTest do
  @moduledoc """
  A GitLab pipeline in `canceling` (fail-fast cancelled the rest, a runner never
  confirmed) is not `pending`: after a bounded grace it resolves to a verdict (bd-2tdu8o).
  """
  use ExUnit.Case, async: false

  alias Wardmast.Mergers.Gitlab
  alias Wardmast.Mergers.Gitlab.Config

  @ref "!42"
  @env_var "GTE_GITLAB_CANCELING_TEST_TOKEN"

  setup do
    System.put_env(@env_var, "test-gitlab-token")

    Config.put_active(%{
      "host" => "gitlab.com",
      "project_id" => 12_345,
      "credentials_ref" => "env:#{@env_var}",
      "default_target_branch" => "main"
    })

    Gitlab.Budget.reset()

    on_exit(fn ->
      Config.clear()
      System.delete_env(@env_var)
    end)

    :ok
  end

  defp json(conn, body), do: conn |> Plug.Conn.put_status(200) |> Req.Test.json(body)

  defp minutes_ago(m),
    do: DateTime.utc_now() |> DateTime.add(-m * 60, :second) |> DateTime.to_iso8601()

  defp get_with(updated_minutes_ago, jobs) do
    pipeline = %{
      "id" => 77,
      "sha" => "abc1234",
      "status" => "canceling",
      "updated_at" => minutes_ago(updated_minutes_ago)
    }

    Req.Test.stub(Wardmast.Mergers.Gitlab.HTTP, fn conn ->
      cond do
        conn.request_path == "/api/v4/projects/12345/merge_requests/42" ->
          json(conn, %{"iid" => 42, "state" => "opened", "sha" => "abc1234"})

        conn.request_path == "/api/v4/projects/12345/merge_requests/42/pipelines" ->
          json(conn, [pipeline])

        String.ends_with?(conn.request_path, "/jobs") ->
          json(conn, jobs)
      end
    end)

    {:ok, result} = Gitlab.get(@ref)
    result
  end

  defp job(id, name, status, extra \\ %{}),
    do: Map.merge(%{"id" => id, "name" => name, "status" => status}, extra)

  test "within the grace period a canceling pipeline is :canceling, not :pending" do
    result = get_with(1, [job(1, "test", "failed"), job(2, "slow", "canceling")])
    assert result.pipeline == :canceling
  end

  test "past the grace a canceling pipeline with a failed job is :failed, naming the job" do
    result =
      get_with(60, [
        job(1, "test 1/4", "failed"),
        job(2, "coverage", "canceled"),
        job(3, "slow", "canceling"),
        job(4, "lint", "failed", %{"allow_failure" => true})
      ])

    assert result.pipeline == :failed
    assert result.block_reason == :ci_failed
    assert result.pipeline_failed_jobs == ["test 1/4"]
  end

  test "past the grace a canceling pipeline with no failed job is :canceled, not a failure" do
    result = get_with(60, [job(2, "coverage", "canceled"), job(3, "slow", "canceling")])
    assert result.pipeline == :canceled
    assert result.block_reason == :ci_cancelled
    assert result.pipeline_failed_jobs == []
  end
end
