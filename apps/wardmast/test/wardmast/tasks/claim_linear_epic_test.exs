defmodule Wardmast.Tasks.ClaimLinearEpicTest do
  @moduledoc """
  Claiming a Linear issue mirrors its parent issue as a `:linear`-tracked
  `:epic` (bd-27nq83), so closing the epic closes the upstream parent too.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Tasks.{Claim, Dependencies, Issue, Workspace}
  alias Wardmast.Trackers.Linear.Config, as: LinearConfig

  require Ash.Query

  @env_var "WARDMAST_CLAIM_LINEAR_EPIC_TEST_TOKEN"
  @viewer "viewer-1"

  setup do
    System.put_env(@env_var, "tok")
    Application.put_env(:wardmast, :linear_http_stub, true)

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "epic-linear",
        prefix: "eln",
        config: %{
          "tracker" => %{
            "type" => "linear",
            "config" => %{"credentials_ref" => "env:#{@env_var}", "team_id" => "team-1"}
          }
        }
      })

    on_exit(fn ->
      LinearConfig.clear()
      Application.delete_env(:wardmast, :linear_http_stub)
      System.delete_env(@env_var)
    end)

    {:ok, ws: ws}
  end

  defp issue(identifier, extra) do
    Map.merge(
      %{
        "id" => "uuid-#{identifier}",
        "identifier" => identifier,
        "title" => "Title #{identifier}",
        "description" => "d",
        "url" => "https://linear.app/x/issue/#{identifier}",
        "state" => %{"id" => "s", "name" => "Todo", "type" => "unstarted"},
        "assignees" => %{"nodes" => [%{"id" => @viewer}]},
        "team" => %{"id" => "team-1", "key" => "ENG"}
      },
      extra
    )
  end

  defp epics(ws) do
    Issue |> Ash.Query.filter(workspace_id == ^ws.id and issue_type == :epic) |> Ash.read!()
  end

  test "mirrors the parent as a :linear epic and a later claim of it reuses that ticket", %{
    ws: ws
  } do
    parent = %{"id" => "uuid-ENG-10", "identifier" => "ENG-10", "title" => "Big epic"}

    Req.Test.stub(Wardmast.Trackers.Linear.HTTP, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      parsed = Jason.decode!(body)

      data =
        cond do
          String.contains?(parsed["query"], "viewer") ->
            %{"viewer" => %{"id" => @viewer}}

          String.contains?(parsed["query"], "query Issue(") ->
            case parsed["variables"]["id"] do
              "ENG-11" -> %{"issue" => issue("ENG-11", %{"parent" => parent})}
              "ENG-10" -> %{"issue" => issue("ENG-10", %{"labels" => %{"nodes" => []}})}
            end

          true ->
            %{"issueUpdate" => %{"success" => true}, "commentCreate" => %{"success" => true}}
        end

      Req.Test.json(conn, %{"data" => data})
    end)

    assert {:ok, :created, child} = Claim.claim(ws, "ENG-11")
    assert [epic] = epics(ws)
    assert epic.tracker_type == :linear
    assert epic.tracker_ref == "ENG-10"
    assert epic.title == "Big epic"
    assert epic.auto_close == true
    assert %{children: [%{issue_id: id}]} = Dependencies.for_issue(epic.id)
    assert id == child.id

    assert {:ok, :existing, again} = Claim.claim(ws, "ENG-10")
    assert again.id == epic.id
    assert [_] = epics(ws)
  end
end
