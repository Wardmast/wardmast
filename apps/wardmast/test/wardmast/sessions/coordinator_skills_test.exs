defmodule Wardmast.Sessions.CoordinatorSkillsTest do
  @moduledoc """
  Bundled coordinator skills materialised into a provisioned session's cwd
  (HC T6, bd-2dzzn9): the runbook templates re-cut as skills, registered in
  the skills registry, written to `<cwd>/.claude/skills/<name>/SKILL.md`.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Sessions
  alias Wardmast.Sessions.CoordinatorSkills
  alias Wardmast.Sessions.Provisioning
  alias Wardmast.Skills
  alias Wardmast.Skills.Seeds
  alias Wardmast.Test.LeakDenylist
  alias Wardmast.Test.SessionEnv
  alias Wardmast.Test.SessionRunnerStub

  @expected ~w(triage-and-file review-gate deploy-watch quota-and-auth pr-patrol external-trackers)

  setup do
    SessionEnv.sandbox("coordinator-skills")
    SessionRunnerStub.reset()
    :ok
  end

  defp launch!(opts \\ []) do
    {:ok, session} = Sessions.launch(Keyword.merge([runner: SessionRunnerStub], opts))
    session
  end

  defp skill_path(session, name, dir \\ ".claude/skills") do
    Path.join([session.cwd || Sessions.Layout.paths(session.id).workspace, dir, name, "SKILL.md"])
  end

  describe "the bundled set" do
    test "names the six runbook-derived skills" do
      assert CoordinatorSkills.names() == @expected
    end

    test "every bundled skill has a body with name + description frontmatter" do
      for name <- CoordinatorSkills.names() do
        body = File.read!(CoordinatorSkills.source_path(name))
        assert body =~ ~r/\A---\nname: #{name}\ndescription: .+\n---\n/, "#{name} frontmatter"
      end
    end

    test "passes the T5 leak denylist (source text)" do
      for name <- CoordinatorSkills.names() do
        body = File.read!(CoordinatorSkills.source_path(name))
        assert LeakDenylist.hits(body) == [], "#{name} contains denylisted strings"
      end
    end
  end

  describe "registry" do
    test "Seeds.seed!/0 registers the bundled coordinator skills" do
      assert :ok = Seeds.seed!()

      for name <- @expected do
        assert {:ok, skill} = Skills.get_skill_by_name(name)
        assert skill.metadata["description"] != nil
      end
    end

    test "seeded coordinator skills are not wired into a worker's workspace config" do
      assert :ok = Seeds.seed!()
      refute Enum.any?(Seeds.seed_names(), &(&1 in @expected))
    end
  end

  describe "provisioning" do
    test "a provisioned coordinator session has the selected skills under .claude/skills/" do
      :ok = Seeds.seed!()
      session = launch!()

      for name <- @expected do
        path = skill_path(session, name)
        assert File.regular?(path), "#{name} missing at #{path}"
        {:ok, skill} = Skills.get_skill_by_name(name)
        assert File.read!(path) == skill.body
      end
    end

    test "the materialised bodies (read back from the session cwd) pass the denylist" do
      :ok = Seeds.seed!()
      session = launch!()

      for name <- @expected do
        assert LeakDenylist.hits(File.read!(skill_path(session, name))) == []
      end
    end

    test "selection comes from the registry: a skill absent from it is skipped" do
      :ok = Seeds.seed!()
      :ok = Skills.delete_skill("pr-patrol")
      session = launch!()

      refute File.exists?(skill_path(session, "pr-patrol"))
      assert File.regular?(skill_path(session, "deploy-watch"))
    end

    test "an operator edit in the registry is what gets materialised" do
      :ok = Seeds.seed!()
      {:ok, skill} = Skills.get_skill_by_name("deploy-watch")
      {:ok, _} = Skills.update_skill(skill, %{body: "# my deploy-watch"})
      session = launch!()

      assert File.read!(skill_path(session, "deploy-watch")) == "# my deploy-watch"
    end

    test "an empty registry provisions cleanly with no skills directory" do
      session = launch!()
      refute File.exists?(Path.join(Path.dirname(skill_path(session, "x")), ".."))
    end

    test "re-provisioning is idempotent" do
      :ok = Seeds.seed!()
      session = launch!()
      assert {:ok, _} = Provisioning.provision(session)
      assert File.regular?(skill_path(session, "triage-and-file"))
    end

    test "the :skills option narrows the selection" do
      :ok = Seeds.seed!()
      {:ok, session} = Sessions.launch(runner: SessionRunnerStub, skills: ["review-gate"])

      assert File.regular?(skill_path(session, "review-gate"))
      refute File.exists?(skill_path(session, "deploy-watch"))
    end

    test "skills: [] opts out entirely" do
      :ok = Seeds.seed!()
      {:ok, session} = Sessions.launch(runner: SessionRunnerStub, skills: [])
      refute File.exists?(skill_path(session, "review-gate"))
    end
  end
end
