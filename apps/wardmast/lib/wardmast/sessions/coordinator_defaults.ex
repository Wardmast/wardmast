defmodule Wardmast.Sessions.CoordinatorDefaults do
  @moduledoc """
  Spend defaults for a hosted coordinator session (bd-7ppo1r, HC T9;
  bd-63wggf G4 / §3.3).

  A coordinator session is an open-ended, interactive agent that an operator
  can leave running. Three defaults keep that from quietly becoming the most
  expensive thing on the host:

    1. **Model and effort.** A launch that names no model gets the `premium`
       tier model at `medium` effort — never the flagship tier. `"flagship"` is
       not a tier this module will resolve under any config: asking for it
       falls back to `premium`. Flagship is a deliberate per-launch choice
       (pass `:model`), not the rung an idle chat sits on.
    2. **One running coordinator per workspace.** A second launch in a
       workspace that already has a live coordinator is refused with
       `{:error, {:coordinator_cap_reached, details}}`, and
       `describe_refusal/1` says how to raise the limit.
    3. **Idle TTL.** See `Wardmast.Sessions.IdleReaper.idle_ttl_ms/0` — the
       default is 6 hours (the ticket's 4–8h window; it was 24h), and the dock
       shows the countdown and a one-click keep-alive.

  ## Configuration

  Via `config :wardmast, :sessions_coordinator_defaults`:

    * `:model_tier` — tier resolved against the workspace's
      `agent.config["tier_models"]` (default `"premium"`; `"flagship"` is
      ignored).
    * `:model` — a literal model id; wins over `:model_tier` and skips the
      workspace lookup.
    * `:effort` — an abstract thinking level (default `"medium"`), resolved to
      CLI argv through the workspace's `thinking_argv` remapping.
    * `:max_per_workspace` — running coordinators allowed per workspace
      (default `1`; `nil` lifts the limit).

  The idle TTL lives with the reaper: `config :wardmast, :sessions_idle_reaper,
  idle_ttl_ms: …`.

  ## Scope

  Only a plain coordinator launch (`kind: :coordinator`, Claude Code, no
  `:command` override, not bound to an issue) is subject to any of this. A
  refine session (issue-bound) pins its own premium/`high` selection
  (`Wardmast.Sessions.Refine`); login and pair sessions are different kinds.
  A caller that passes `:model`, `:thinking` or `:thinking_argv` keeps what it
  passed.
  """

  require Ash.Query
  require Logger

  alias Wardmast.Agents.Claude.Config, as: ClaudeConfig
  alias Wardmast.Sessions.Session
  alias Wardmast.Tasks.Workspace

  @default_tier "premium"
  @default_effort "medium"
  @default_cap 1
  @resolve_timeout_ms 5_000

  @doc "The tier the default model is resolved from. Never `\"flagship\"`."
  @spec model_tier() :: String.t()
  def model_tier do
    case cfg(:model_tier, @default_tier) do
      tier when is_binary(tier) and tier not in ["", "flagship"] -> tier
      _ -> @default_tier
    end
  end

  @doc "The abstract effort level a default launch runs at."
  @spec effort() :: String.t()
  def effort do
    case cfg(:effort, @default_effort) do
      level when is_binary(level) and level != "" -> level
      _ -> @default_effort
    end
  end

  @doc "Running coordinators allowed per workspace; `nil` means unlimited."
  @spec max_per_workspace() :: pos_integer() | nil
  def max_per_workspace do
    case Application.get_env(:wardmast, :sessions_coordinator_defaults, [])
         |> Keyword.fetch(:max_per_workspace) do
      {:ok, n} when is_integer(n) and n > 0 -> n
      {:ok, nil} -> nil
      _ -> @default_cap
    end
  end

  @doc """
  Fill `opts` with the default model/effort when the launch is a plain
  coordinator launch and did not choose them itself. Each of model and effort
  is defaulted independently.
  """
  @spec apply_defaults(keyword()) :: keyword()
  def apply_defaults(opts) do
    if subject?(opts) do
      selection = selection(Keyword.get(opts, :workspace_id))

      opts
      |> put_new_present(:model, selection.model)
      |> put_effort(selection)
    else
      opts
    end
  end

  @doc """
  `:ok`, or `{:error, {:coordinator_cap_reached, details}}` when launching
  `opts` would exceed `max_per_workspace/0`. `details` is
  `%{workspace_id:, cap:, running: [session_id]}`.
  """
  @spec check_cap(keyword()) :: :ok | {:error, {:coordinator_cap_reached, map()}}
  def check_cap(opts) do
    cap = max_per_workspace()

    if subject?(opts) and cap != nil do
      workspace_id = Keyword.get(opts, :workspace_id)
      running = running_ids(workspace_id)

      if length(running) >= cap do
        {:error,
         {:coordinator_cap_reached, %{workspace_id: workspace_id, cap: cap, running: running}}}
      else
        :ok
      end
    else
      :ok
    end
  end

  @doc "The operator-facing message for a `:coordinator_cap_reached` refusal."
  @spec describe_refusal(map()) :: String.t()
  def describe_refusal(%{workspace_id: workspace_id, cap: cap, running: running}) do
    where = if workspace_id, do: "this workspace", else: "the cross-workspace scope"
    count = length(running)

    "#{where} already has #{count} running coordinator#{if count == 1, do: "", else: "s"} " <>
      "(#{Enum.join(running, ", ")}) and the limit is #{cap} — end or reuse it, or raise " <>
      "`:max_per_workspace` in `config :wardmast, :sessions_coordinator_defaults`"
  end

  @doc """
  The model and effort a default launch in `workspace_id` runs with:
  `%{model:, thinking:, thinking_argv:}`. Never raises — an unreadable
  workspace config falls back to the built-in tier defaults.
  """
  @spec selection(String.t() | nil) :: %{
          model: String.t() | nil,
          thinking: String.t(),
          thinking_argv: [String.t()]
        }
  def selection(workspace_id) do
    level = effort()
    literal = cfg(:model, nil)
    tier = model_tier()

    resolve = fn ->
      %{
        model:
          if(is_binary(literal) and literal != "",
            do: literal,
            else: ClaudeConfig.model_for_tier(tier)
          ),
        thinking: level,
        thinking_argv: ClaudeConfig.thinking_argv(level)
      }
    end

    case workspace(workspace_id) do
      nil -> resolve.()
      %Workspace{} = ws -> resolve_in_workspace(ws, resolve, tier, level)
    end
  end

  # `put_active/1` writes the process dictionary, so resolve in a throwaway
  # task — the same isolation (and the same `async_nolink` reasoning) as
  # `Wardmast.Sessions.Refine.agent_selection/1`.
  defp resolve_in_workspace(workspace, resolve, tier, level) do
    task =
      Task.Supervisor.async_nolink(Wardmast.TaskSupervisor, fn ->
        ClaudeConfig.put_active(workspace)
        resolve.()
      end)

    case Task.yield(task, @resolve_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, selection} ->
        %{selection | model: selection.model || fallback_model(tier)}

      other ->
        Logger.warning(
          "Sessions.CoordinatorDefaults: could not read the agent config for workspace " <>
            "#{workspace.id} (#{inspect(other)}); using the built-in #{tier} model"
        )

        %{
          model: fallback_model(tier),
          thinking: level,
          thinking_argv: Map.get(ClaudeConfig.default_thinking_argv(), level, [])
        }
    end
  end

  defp fallback_model(tier), do: Map.get(ClaudeConfig.default_tier_models(), tier)

  defp workspace(id) when is_binary(id) and id != "" do
    case Ash.get(Workspace, id) do
      {:ok, %Workspace{} = ws} -> ws
      _ -> nil
    end
  end

  defp workspace(_), do: nil

  @doc """
  Whether launch `opts` describe a plain coordinator launch — the only kind
  these defaults (and `Wardmast.Sessions.LaunchGate`, HC T10) govern: kind
  `:coordinator`, Claude Code, no `:command` override, not bound to an issue.
  """
  @spec subject?(keyword()) :: boolean()
  def subject?(opts) do
    Keyword.get(opts, :kind, :coordinator) == :coordinator and
      Keyword.get(opts, :provider, :claude_code) == :claude_code and
      is_nil(Keyword.get(opts, :issue_id)) and
      is_nil(Keyword.get(opts, :command))
  end

  defp running_ids(workspace_id) do
    Session
    |> Ash.Query.filter(kind == :coordinator and status in [:starting, :running])
    |> Ash.Query.filter(is_nil(issue_id))
    |> filter_workspace(workspace_id)
    |> Ash.read!()
    |> Enum.map(& &1.id)
  end

  defp filter_workspace(query, nil), do: Ash.Query.filter(query, is_nil(workspace_id))
  defp filter_workspace(query, id), do: Ash.Query.filter(query, workspace_id == ^id)

  defp put_new_present(opts, key, value) do
    if Keyword.has_key?(opts, key) or is_nil(value), do: opts, else: Keyword.put(opts, key, value)
  end

  defp put_effort(opts, selection) do
    if Keyword.has_key?(opts, :thinking) or Keyword.has_key?(opts, :thinking_argv) do
      opts
    else
      opts
      |> Keyword.put(:thinking, selection.thinking)
      |> Keyword.put(:thinking_argv, selection.thinking_argv)
    end
  end

  defp cfg(key, default) do
    case Application.get_env(:wardmast, :sessions_coordinator_defaults, []) |> Keyword.get(key) do
      nil -> default
      value -> value
    end
  end
end
