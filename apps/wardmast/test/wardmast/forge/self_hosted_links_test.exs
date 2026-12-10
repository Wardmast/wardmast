defmodule Wardmast.Forge.SelfHostedLinksTest do
  use ExUnit.Case, async: false

  alias Wardmast.Mergers.Github, as: Merger
  alias Wardmast.Mergers.Github.Config, as: MergerConfig
  alias Wardmast.Trackers.GitHub, as: Tracker
  alias Wardmast.Trackers.GitHub.Config, as: TrackerConfig

  setup do
    MergerConfig.put_active(%{
      "base_url" => "https://ghe.corp/api/v3",
      "owner" => "acme",
      "repo" => "app"
    })

    TrackerConfig.put_active(%{
      "base_url" => "https://ghe.corp/api/v3",
      "owner" => "acme",
      "repo" => "app"
    })

    on_exit(fn ->
      MergerConfig.clear()
      TrackerConfig.clear()
    end)
  end

  test "no link path targets github.com when a GHE host is configured" do
    links = [
      Merger.link_for("acme/app#7"),
      Merger.link_for("7"),
      Tracker.link_for("12")
    ]

    for link <- links do
      assert String.starts_with?(link, "https://ghe.corp/acme/app/"), link
      refute link =~ "github.com"
    end
  end
end
