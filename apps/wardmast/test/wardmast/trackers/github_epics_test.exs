defmodule Wardmast.Trackers.GitHubEpicsTest do
  @moduledoc """
  Native GitHub epics (bd-4pvge3): Sub-issues linking, Issue Types on create,
  `search_stories({:epic, n})`, and `epic_for/1` (native parent first, Milestone
  read fallback).
  """
  use ExUnit.Case, async: false

  alias Wardmast.Trackers.GitHub
  alias Wardmast.Trackers.GitHub.{Config, Error}

  @owner "ryanrborn"
  @repo "arbiter"
  @env_var "GTE_GITHUB_EPICS_TEST_TOKEN"
  @base "/repos/#{@owner}/#{@repo}/issues"

  setup do
    System.put_env(@env_var, "test-github-token")

    Config.put_active(%{
      "owner" => @owner,
      "repo" => @repo,
      "credentials_ref" => "env:#{@env_var}"
    })

    on_exit(fn ->
      Config.clear()
      System.delete_env(@env_var)
    end)

    :ok
  end

  # Routes every request to `fun.(method, path, decoded_body, conn)` and records
  # `{method, path, body}` to the test process.
  defp route(fun) do
    test = self()

    Req.Test.stub(Wardmast.Trackers.GitHub.HTTP, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      send(test, {:req, conn.method, conn.request_path, body})
      fun.(conn.method, conn.request_path, body, conn)
    end)
  end

  defp json(conn, status, body), do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

  describe "link_parent/2" do
    test "resolves the child's integer id and POSTs it as sub_issue_id under the parent" do
      route(fn
        "GET", @base <> "/7", _, conn ->
          json(conn, 200, %{"number" => 7, "id" => 9_001_234})

        "POST", @base <> "/42/sub_issues", _, conn ->
          json(conn, 201, %{"number" => 42})
      end)

      assert :ok = GitHub.link_parent("7", "42")

      assert_received {:req, "POST", @base <> "/42/sub_issues", body}
      assert body == %{"sub_issue_id" => 9_001_234, "replace_parent" => true}
    end

    test "a milestone ref is not a sub-issue parent" do
      assert {:error, :not_supported} = GitHub.link_parent("7", "milestone-3")
    end

    for status <- [403, 422] do
      test "#{status} (limit/permission) degrades to a cross-link comment and returns :ok" do
        route(fn
          "GET", @base <> "/7", _, conn ->
            json(conn, 200, %{"number" => 7, "id" => 11})

          "POST", @base <> "/42/sub_issues", _, conn ->
            json(conn, unquote(status), %{"message" => "Validation Failed: limit of 100"})

          "GET", @base <> "/7/comments", _, conn ->
            json(conn, 200, [])

          "POST", @base <> "/7/comments", _, conn ->
            json(conn, 201, %{"id" => 1})
        end)

        assert :ok = GitHub.link_parent("7", "42")

        assert_received {:req, "POST", @base <> "/7/comments", %{"body" => body}}
        assert body =~ "Parent epic: #42"
      end
    end

    test "the cross-link comment is not duplicated" do
      route(fn
        "GET", @base <> "/7", _, conn ->
          json(conn, 200, %{"number" => 7, "id" => 11})

        "POST", @base <> "/42/sub_issues", _, conn ->
          json(conn, 422, %{"message" => "Validation Failed"})

        "GET", @base <> "/7/comments", _, conn ->
          json(conn, 200, [%{"body" => "Parent epic: #42"}])
      end)

      assert :ok = GitHub.link_parent("7", "42")
      refute_received {:req, "POST", @base <> "/7/comments", _}
    end

    test "a cross-link to a longer parent number (#421) does not suppress the one for #42" do
      route(fn
        "GET", @base <> "/7", _, conn ->
          json(conn, 200, %{"number" => 7, "id" => 11})

        "POST", @base <> "/42/sub_issues", _, conn ->
          json(conn, 422, %{"message" => "Validation Failed"})

        "GET", @base <> "/7/comments", _, conn ->
          json(conn, 200, [%{"body" => "Parent epic: #421"}])

        "POST", @base <> "/7/comments", _, conn ->
          json(conn, 201, %{"id" => 1})
      end)

      assert :ok = GitHub.link_parent("7", "42")
      assert_received {:req, "POST", @base <> "/7/comments", %{"body" => "Parent epic: #42"}}
    end

    test "a 5xx is returned as an error without a comment fallback" do
      route(fn
        "GET", @base <> "/7", _, conn ->
          json(conn, 200, %{"number" => 7, "id" => 11})

        "POST", @base <> "/42/sub_issues", _, conn ->
          json(conn, 500, %{"message" => "boom"})
      end)

      assert {:error, %Error{kind: :server_error}} = GitHub.link_parent("7", "42")
      refute_received {:req, "POST", @base <> "/7/comments", _}
    end

    test "a missing child is an error" do
      route(fn "GET", @base <> "/7", _, conn -> json(conn, 404, %{"message" => "Not Found"}) end)
      assert {:error, %Error{kind: :not_found}} = GitHub.link_parent("7", "42")
    end
  end

  describe "unlink_parent/2" do
    test "DELETEs the sub_issue by integer id" do
      route(fn
        "GET", @base <> "/7", _, conn -> json(conn, 200, %{"number" => 7, "id" => 55})
        "DELETE", @base <> "/42/sub_issue", _, conn -> json(conn, 200, %{"number" => 42})
      end)

      assert :ok = GitHub.unlink_parent("7", "42")
      assert_received {:req, "DELETE", @base <> "/42/sub_issue", %{"sub_issue_id" => 55}}
    end

    test "an already-detached child (404/422) is :ok" do
      route(fn
        "GET", @base <> "/7", _, conn -> json(conn, 200, %{"number" => 7, "id" => 55})
        "DELETE", _, _, conn -> json(conn, 404, %{"message" => "Not Found"})
      end)

      assert :ok = GitHub.unlink_parent("7", "42")
    end

    test "a milestone ref is not supported" do
      assert {:error, :not_supported} = GitHub.unlink_parent("7", "milestone-3")
    end
  end

  describe "create/1 with epics" do
    test "sets \"type\" to the Epic issue type when the org exposes it, keeping the label" do
      route(fn
        "GET", "/orgs/#{@owner}/issue-types", _, conn ->
          json(conn, 200, [
            %{"id" => 1, "name" => "Bug", "is_enabled" => true},
            %{"id" => 2, "name" => "Epic", "is_enabled" => true}
          ])

        "POST", @base, _, conn ->
          json(conn, 201, %{"number" => 99, "id" => 990})
      end)

      assert {:ok, "99"} = GitHub.create(%{title: "Big", issue_type: "epic"})

      assert_received {:req, "POST", @base, body}
      assert body["type"] == "Epic"
      assert "type: epic" in body["labels"]
    end

    test "omits \"type\" when no Epic issue type is defined" do
      route(fn
        "GET", _, _, conn -> json(conn, 404, %{"message" => "Not Found"})
        "POST", @base, _, conn -> json(conn, 201, %{"number" => 99, "id" => 990})
      end)

      assert {:ok, "99"} = GitHub.create(%{title: "Big", issue_type: "epic"})

      assert_received {:req, "POST", @base, body}
      refute Map.has_key?(body, "type")
      assert body["labels"] == ["type: epic"]
    end

    test "does not query issue types for non-epic creates" do
      route(fn "POST", @base, _, conn -> json(conn, 201, %{"number" => 5, "id" => 50}) end)

      assert {:ok, "5"} = GitHub.create(%{title: "Plain", issue_type: "bug"})
      refute_received {:req, "GET", _, _}
    end

    test "attaches the new issue under :parent_ref using its integer id" do
      route(fn
        "POST", @base, _, conn -> json(conn, 201, %{"number" => 99, "id" => 990})
        "POST", @base <> "/42/sub_issues", _, conn -> json(conn, 201, %{"number" => 42})
      end)

      assert {:ok, "99"} = GitHub.create(%{title: "Child", parent_ref: "42"})

      assert_received {:req, "POST", @base <> "/42/sub_issues", body}
      assert body == %{"sub_issue_id" => 990, "replace_parent" => true}
    end

    test "a failing parent link never fails the create" do
      route(fn
        "POST", @base, _, conn -> json(conn, 201, %{"number" => 99, "id" => 990})
        "POST", @base <> "/42/sub_issues", _, conn -> json(conn, 500, %{"message" => "boom"})
      end)

      assert {:ok, "99"} = GitHub.create(%{title: "Child", parent_ref: "42"})
    end

    test "a milestone :parent_ref is ignored" do
      route(fn "POST", @base, _, conn -> json(conn, 201, %{"number" => 99, "id" => 990}) end)

      assert {:ok, "99"} = GitHub.create(%{title: "Child", parent_ref: "milestone-2"})
      refute_received {:req, "POST", @base <> "/milestone-2/sub_issues", _}
    end
  end

  describe "extract_issue_type/1 with native Issue Types" do
    test "an Epic issue type maps to :epic" do
      assert {:ok, :epic} = GitHub.extract_issue_type(%{"type" => %{"name" => "Epic"}})
    end

    test "the native type wins over a conflicting label" do
      issue = %{"type" => %{"name" => "Epic"}, "labels" => [%{"name" => "bug"}]}
      assert {:ok, :epic} = GitHub.extract_issue_type(issue)
    end

    test "a non-epic native type falls through to labels" do
      issue = %{"type" => %{"name" => "Bug"}, "labels" => [%{"name" => "chore"}]}
      assert {:ok, :chore} = GitHub.extract_issue_type(issue)
    end
  end

  describe "epic_for/1" do
    test "prefers the native parent issue" do
      route(fn "GET", @base <> "/7/parent", _, conn ->
        json(conn, 200, %{"number" => 42, "title" => "The epic", "body" => "Scope"})
      end)

      assert {:ok, %{ref: "42", title: "The epic", description: "Scope"}} =
               GitHub.epic_for(%{
                 "number" => 7,
                 "milestone" => %{"number" => 3, "title" => "v1"}
               })
    end

    test "falls back to the milestone when there is no native parent" do
      route(fn "GET", @base <> "/7/parent", _, conn ->
        json(conn, 404, %{"message" => "Not Found"})
      end)

      assert {:ok, %{ref: "milestone-3", title: "v1", description: "d"}} =
               GitHub.epic_for(%{
                 "number" => 7,
                 "milestone" => %{"number" => 3, "title" => "v1", "description" => "d"}
               })
    end

    test "falls back to the milestone when the parent lookup errors" do
      route(fn "GET", _, _, conn -> json(conn, 500, %{"message" => "boom"}) end)

      assert {:ok, %{ref: "milestone-3"}} =
               GitHub.epic_for(%{
                 "number" => 7,
                 "milestone" => %{"number" => 3, "title" => "v1"}
               })
    end

    test "is nil with neither parent nor milestone" do
      route(fn "GET", _, _, conn -> json(conn, 404, %{"message" => "Not Found"}) end)
      assert nil == GitHub.epic_for(%{"number" => 7})
    end

    test "milestone-only issue maps without a number (no API call)" do
      assert {:ok, %{ref: "milestone-3"}} =
               GitHub.epic_for(%{"milestone" => %{"number" => 3, "title" => "v1"}})
    end
  end

  describe "search_stories/1" do
    test "{:epic, n} lists the epic's sub-issues as summaries" do
      route(fn "GET", @base <> "/42/sub_issues", _, conn ->
        json(conn, 200, [
          %{"number" => 7, "title" => "A", "state" => "open", "html_url" => "u7"},
          %{"number" => 8, "title" => "B", "state" => "closed", "html_url" => "u8"}
        ])
      end)

      assert {:ok, [%{ref: "7", title: "A", status: :open}, %{ref: "8", status: :closed}]} =
               GitHub.search_stories({:epic, "42"})
    end

    test "{:epic, milestone-n} lists issues in the milestone" do
      route(fn "GET", @base, _, conn ->
        assert conn.query_string =~ "milestone=3"
        json(conn, 200, [%{"number" => 7, "title" => "A", "state" => "open"}])
      end)

      assert {:ok, [%{ref: "7"}]} = GitHub.search_stories({:epic, "milestone-3"})
    end

    test "{:epic, n} surfaces API errors" do
      route(fn "GET", _, _, conn -> json(conn, 404, %{"message" => "Not Found"}) end)
      assert {:error, %Error{kind: :not_found}} = GitHub.search_stories({:epic, "42"})
    end

    test "{:query, q} searches repo issues by text" do
      route(fn "GET", "/search/issues", _, conn ->
        json(conn, 200, %{"items" => [%{"number" => 7, "title" => "A", "state" => "open"}]})
      end)

      assert {:ok, [%{ref: "7"}]} = GitHub.search_stories({:query, "thing"})
    end
  end
end
