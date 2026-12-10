defmodule Wardmast.Doctor.ScopeTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Doctor.Scope
  alias Wardmast.Providers.Pause
  alias Wardmast.Tasks.Workspace

  defp workspace!(config) do
    Ash.create!(Workspace, %{name: "scope-#{System.unique_integer([:positive])}", config: config})
  end

  defp report_for(workspaces), do: Scope.report(workspaces: workspaces)

  test "a workspace with no config uses claude only; nothing is paused" do
    r = report_for([workspace!(%{})])

    assert %{in_use: true, paused: false} = r.providers["claude"]
    assert %{in_use: false} = r.providers["gemini"]
    assert %{in_use: false} = r.providers["codex"]
    assert %{in_use: false} = r.providers["grok"]
    assert r.podman_in_use == false
    assert r.egress_enforced == false
  end

  test "an agent.type list puts agy (gemini) and codex in use, naming the workspace" do
    ws = workspace!(%{"agent" => %{"type" => ["claude", "gemini", "codex"]}})
    r = report_for([ws])

    assert %{in_use: true, workspaces: [name]} = r.providers["gemini"]
    assert name == ws.name
    assert r.providers["codex"].in_use
  end

  test "grok routing counts as in use" do
    r = report_for([workspace!(%{"routing" => %{"grok" => %{"enabled" => true}}})])
    assert r.providers["grok"].in_use
  end

  test "a provider-wide pause is reported, and only for that provider" do
    ws = workspace!(%{"agent" => %{"type" => ["claude", "gemini"]}})
    {:ok, _} = Pause.pause("antigravity", by: "test", reason: "doctor scope test")

    r = report_for([ws])

    assert %{in_use: true, paused: true} = r.providers["gemini"]
    assert %{paused: false} = r.providers["claude"]
  end

  test "sandbox.backend podman, a podman review backend or a repo override each count" do
    for config <- [
          %{"agent" => %{"security" => %{"sandbox" => %{"backend" => "podman"}}}},
          %{"agent" => %{"security" => %{"sandbox" => %{"review_backend" => "podman"}}}},
          %{
            "agent" => %{
              "security" => %{
                "repos" => %{"tonic" => %{"sandbox" => %{"backend" => "podman"}}}
              }
            }
          }
        ] do
      assert report_for([workspace!(config)]).podman_in_use, inspect(config)
    end
  end

  test "an egress allowlist or none counts, including from a repo override" do
    for config <- [
          %{"agent" => %{"security" => %{"sandbox" => %{"egress" => "allowlist"}}}},
          %{"agent" => %{"security" => %{"sandbox" => %{"egress" => "none"}}}},
          %{
            "agent" => %{
              "security" => %{"repos" => %{"tonic" => %{"sandbox" => %{"egress" => "none"}}}}
            }
          }
        ] do
      assert report_for([workspace!(config)]).egress_enforced, inspect(config)
    end
  end

  test "podman_in_use accounts for sandbox.families overrides" do
    ws =
      workspace!(%{
        "agent" => %{
          "security" => %{
            "sandbox" => %{
              "backend" => "bwrap",
              "families" => %{"anthropic" => %{"backend" => "podman"}}
            }
          }
        }
      })

    assert report_for([ws]).podman_in_use
  end

  test "sandbox_family_overrides lists workspace and repo-scoped overrides with inherited backend" do
    clean_ws = workspace!(%{"agent" => %{"security" => %{"sandbox" => %{"backend" => "podman"}}}})
    assert report_for([clean_ws]).sandbox_family_overrides == []

    vstim =
      workspace!(%{
        "agent" => %{
          "security" => %{
            "sandbox" => %{
              "backend" => "auto",
              "local_backend" => "podman",
              "review_backend" => "podman",
              "families" => %{
                "agy" => %{"local_backend" => "bwrap", "review_backend" => "bwrap"}
              }
            },
            "repos" => %{
              "vstim/app" => %{
                "sandbox" => %{
                  "backend" => "podman",
                  "families" => %{"claude" => %{"backend" => "bwrap"}}
                }
              }
            }
          }
        }
      })

    overrides = report_for([vstim]).sandbox_family_overrides

    assert Enum.any?(overrides, fn row ->
             row.workspace == vstim.name and row.scope == "workspace" and row.family == "google" and
               row.overrides == %{"local_backend" => "bwrap", "review_backend" => "bwrap"} and
               row.inherited == %{"local_backend" => "podman", "review_backend" => "podman"}
           end)

    assert Enum.any?(overrides, fn row ->
             row.workspace == vstim.name and row.scope == "repo:vstim/app" and
               row.family == "anthropic" and
               row.overrides == %{"backend" => "bwrap"} and
               row.inherited == %{"backend" => "podman"}
           end)
  end
end

defmodule Wardmast.Doctor.ScopePlacementNodesTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Doctor.Scope
  alias Wardmast.Tasks.Workspace

  defp ws!(name, worker) do
    Ash.create!(Workspace, %{
      name: "#{name}-#{System.unique_integer([:positive])}",
      config: %{"worker" => worker}
    })
  end

  test "reports each workspace's effective node set" do
    nodes = [
      %{id: "n1", name: "mesaana", kind: :machine, labels: [], state: :online},
      %{id: "n2", name: "vstim-k8s", kind: :cluster, labels: [], state: :online}
    ]

    open = ws!("open", %{"placement" => "prefer_remote"})
    pinned = ws!("pinned", %{"placement" => "remote_only", "placement_nodes" => ["kind:machine"]})
    local = ws!("local", %{})

    r = Scope.report(workspaces: [open, pinned, local], nodes: nodes)
    by_name = Map.new(r.placement_nodes, &{&1.workspace, &1})

    assert %{mode: "prefer_remote", allowlist: nil, nodes: ["mesaana", "vstim-k8s"]} =
             by_name[open.name]

    assert %{mode: "remote_only", allowlist: "kind:machine", nodes: ["mesaana"]} =
             by_name[pinned.name]

    assert %{mode: "local_only", nodes: []} = by_name[local.name]
  end
end
