defmodule WardmastWeb.UserDocsRoutesTest do
  @moduledoc "Every dashboard path the end-user guide names is a real route."
  use ExUnit.Case, async: true

  @dir Path.expand("../../../../../docs/user", __DIR__)

  test "dashboard paths named in docs/user exist in the router" do
    paths =
      @dir
      |> Path.join("*.md")
      |> Path.wildcard()
      |> Enum.flat_map(fn page ->
        ~r/`(\/(?:welcome|settings(?:\/[a-z-]+)?|about|providers|usage|workers|tasks(?:\/new)?|merge_queue|reviews))`/
        |> Regex.scan(File.read!(page))
        |> Enum.map(fn [_, p] -> p end)
      end)
      |> Enum.uniq()

    assert paths != []
    assert "/welcome" in paths and "/settings/key-backup" in paths

    for path <- paths do
      assert match?(%{}, Phoenix.Router.route_info(WardmastWeb.Router, "GET", path, "localhost")),
             "docs name #{path}, which is not a route"
    end
  end
end
