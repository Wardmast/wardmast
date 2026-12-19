defmodule Archeto.Nodes.PlacementPodModeHoldTest do
  @moduledoc "bd-yprynn: the hold for a pod-mode server that has no image builder."
  use ExUnit.Case, async: true

  alias Archeto.Nodes.Placement

  test "image_hold/2 says the pod has no builder, and does not promise the image will publish" do
    reason =
      {:image_unavailable, {:pod_mode_no_builder, %{needs: :worker_image, repo_custom?: false}}}

    info = Placement.image_hold(%{task_id: "bd-1"}, reason)

    assert info.message =~ "no image builder"
    refute info.message =~ "starts when the image publishes"
    assert info.phrase =~ "no image builder"
    assert info.image_error == reason
  end

  test "bd-iy285l: with no nodes.registry the hold names the setting, not a missing builder" do
    reason =
      {:image_unavailable,
       {:pod_mode_no_builder, %{needs: :registry, repo_custom?: false, worker_base: nil}}}

    info = Placement.image_hold(%{task_id: "bd-1"}, reason)

    assert info.phrase =~ "nodes.registry"
    refute info.phrase =~ "no image builder in this pod"
    assert info.message =~ "nodes.registry is not set"
    refute info.message =~ "starts when the image publishes"
    assert info.image_error == reason
  end

  test "image_hold/2 is unchanged for any other reason" do
    info = Placement.image_hold(%{task_id: "bd-1"}, {:timeout, 5})
    assert info.message =~ "starts when the image publishes"
  end
end
