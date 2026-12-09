defmodule Wardmast.Sessions.CoordinatorSkills do
  @moduledoc """
  The bundled coordinator skills (HC T6, bd-2dzzn9; design bd-63wggf §3.1(2)).

  The operator-facing runbook templates (`arb init`'s `docs/*.md`) and the
  filing doctrine, re-cut as Claude Code skills a coordinator session can
  invoke on demand instead of carrying every runbook in its `CLAUDE.md`:

    * `triage-and-file`   — filing conventions: priority, difficulty, `issue_type`
    * `review-gate`       — ReviewGate verdicts that look wrong but are not
    * `deploy-watch`      — deploying a release and proving it landed
    * `quota-and-auth`    — expired agent auth, 429 vs 529, the quota gauge
    * `pr-patrol`         — what PR patrol files and how to scope it
    * `external-trackers` — tracker quirks (gated transitions, `status_map`, ...)

  ## Source of truth

  The bodies live in `priv/coordinator_skills/<name>.md` and are seeded into
  the skills registry by `Wardmast.Skills.Seeds` (insert-if-absent, so an
  operator edit survives). **The registry is what provisioning reads**, not
  these files — selection and shadowing (a workspace-scoped skill beats the
  global one of the same name) are the registry's.

  They ship to every installation, so `Wardmast.Sessions.CoordinatorSkillsTest`
  holds them to the same leak denylist as the bundled doctrine.

  ## Materialisation

  `materialize/3` is one step of `Wardmast.Sessions.Provisioning`: it writes
  the selected skills into the session's **cwd** under the provider's skills
  directory (`.claude/skills/<name>/SKILL.md` for Claude) via
  `Wardmast.Skills.Materializer` — the same writer workers use, so the layout,
  usage counter and git-exclude behave identically. Only `:coordinator`
  sessions get them: a pair session's cwd is a ticket worktree and a refine
  session's is a repository checkout, and neither is a coordinator.
  """

  alias Wardmast.Sessions.Session
  alias Wardmast.Skills
  alias Wardmast.Skills.Materializer

  require Logger

  @names ~w(triage-and-file review-gate deploy-watch quota-and-auth pr-patrol external-trackers)

  @doc "The bundled coordinator skill names, in materialisation order."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "The shipped source file of the bundled skill `name`."
  @spec source_path(String.t()) :: Path.t()
  def source_path(name) when name in @names do
    Path.join([Application.app_dir(:wardmast, "priv"), "coordinator_skills", name <> ".md"])
  end

  @doc """
  The one-line `description:` from the bundled skill `name`'s frontmatter.
  Raises when the file has none — `CoordinatorSkillsTest` pins that it does.
  """
  @spec description(String.t()) :: String.t()
  def description(name) do
    [_, description] =
      Regex.run(~r/\A---\n.*?^description: (.+)$/ms, File.read!(source_path(name)))

    String.trim(description)
  end

  @doc """
  Materialise the selected skills into `cwd`. `opts[:skills]` overrides the
  selection (a list of registry names; `[]` writes nothing); the default is
  every bundled name. Each name is resolved through the registry with
  workspace shadowing; a name the registry does not have is skipped.

  Returns `{:ok, [written_name]}`; never fails the provision — skills are
  advisory, and a session without them still reaches a working prompt.
  """
  @spec materialize(Session.t(), Path.t(), keyword()) :: {:ok, [String.t()]}
  def materialize(%Session{kind: :coordinator, issue_id: nil} = session, cwd, opts) do
    resolved =
      opts
      |> Keyword.get(:skills, @names)
      |> Enum.flat_map(&resolve(&1, session.workspace_id))

    Materializer.materialize(cwd, resolved, materializer_provider(session.provider))
  end

  def materialize(%Session{}, _cwd, _opts), do: {:ok, []}

  defp resolve(name, workspace_id) do
    case Skills.resolve_skill(name, workspace_id) do
      {:ok, skill} ->
        [%{skill: skill, activation: :situational}]

      {:error, reason} ->
        Logger.debug(
          "Wardmast.Sessions.CoordinatorSkills: skill #{inspect(name)} not in the registry: " <>
            inspect(reason)
        )

        []
    end
  end

  # agy discovers workspace skills under `.agents/skills`; the Materializer
  # keys that on `:gemini`.
  defp materializer_provider(:agy), do: :gemini
  defp materializer_provider(provider), do: provider
end
