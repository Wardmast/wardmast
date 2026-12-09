defmodule Wardmast.Sessions.LaunchGate do
  @moduledoc """
  The **quota-aware launch gate** for hosted coordinator sessions (bd-cq6kua,
  HC T10; bd-63wggf G4 / §3.3): before a coordinator session is launched, ask
  `Wardmast.Quota` whether the account it will spend from is near its limit,
  and warn or refuse per policy.

  ## "Near its limit" is the quota gate's own verdict

  There is no second definition here. The gate reads the account's latest
  Claude snapshot (`Wardmast.Quota.latest_for_provider/2`) and asks
  `Wardmast.Quota.Gate.gating_window/3` under the account + workspace policy
  (`Wardmast.Quota.gate_policy/2`) — the verdict that holds worker dispatch
  and that `quota_get` / `arb quota` report as `gating_window`. So the account
  is near its limit exactly when Quota says a window is binding: the provider
  refusing (5h status past plan, 7d rejected), 5h utilization at or past the
  `throttle_threshold` ceiling, 7d at or past `weekly_threshold`, or their
  paced equivalents. The reason is `Wardmast.Quota.Gate.hold_phrase/3`'s.

  No snapshot (the probe is off, or nothing captured yet) fails open, as the
  dispatch gate does: a launch is never blocked on missing data, and an error
  reading the quota is logged and treated the same way. The workspace's
  `on_exhaustion: continue` mode is not consulted — it decides whether
  *workers* run past the cap; this policy decides about coordinators.

  ## Policy

  `config :wardmast, :sessions_launch_gate, policy: …`:

    * `:warn` (default) — the launch goes ahead; the warning is logged, kept
      on the row as `Session.launch_warning` and shown by the launch surfaces.
    * `:refuse` — `Wardmast.Sessions.launch/1` returns
      `{:error, {:quota_near_limit, details}}` before anything is created;
      `describe_refusal/1` is the operator-facing message.
    * `:off` — no check.

  The string forms (`"warn"`, …) are accepted too; anything else reads as the
  default.

  ## Which account, which launches

  The account named by the launch's `:account` (a slug, `claude:slug` or an
  id), else the one the session's spend is metered under — the hop
  `Wardmast.Sessions.UsageIngest` takes: the workspace's Claude account
  (`Wardmast.Quota.account_id/2`), else the install-wide one
  (`Wardmast.Accounts.Resolver.install_account_id/1`, read without minting).
  Only a plain coordinator launch is gated —
  `Wardmast.Sessions.CoordinatorDefaults.subject?/1`, the same scope as T9's
  spend defaults; a relaunch is a launch and is gated too.
  """

  require Logger

  alias Wardmast.Accounts
  alias Wardmast.Accounts.ProviderAccount
  alias Wardmast.Accounts.Resolver
  alias Wardmast.Quota
  alias Wardmast.Quota.Gate
  alias Wardmast.Sessions.CoordinatorDefaults
  alias Wardmast.Tasks.Workspace

  @policies [:warn, :refuse, :off]
  @default_policy :warn

  @typedoc """
  Why the account reads as near its limit: the binding window as
  `Wardmast.Quota.Gate.gating_window/3` reports it, plus the account and the
  human `reason`.
  """
  @type details :: %{
          account_id: String.t(),
          account: String.t() | nil,
          window: String.t() | nil,
          signal: atom(),
          status: String.t() | nil,
          utilization: float() | nil,
          threshold: float() | nil,
          reason: String.t() | nil
        }

  @doc "The configured policy: `:warn` (default), `:refuse` or `:off`."
  @spec policy() :: :warn | :refuse | :off
  def policy do
    case :wardmast |> Application.get_env(:sessions_launch_gate, []) |> Keyword.get(:policy) do
      policy when policy in @policies -> policy
      policy when is_binary(policy) -> from_string(policy)
      _ -> @default_policy
    end
  end

  defp from_string(policy) do
    Enum.find(@policies, @default_policy, &(Atom.to_string(&1) == policy))
  end

  @doc """
  Gate a launch. `{:ok, opts}` lets it go ahead — with `:launch_warning` put
  into `opts` when it goes ahead under `:warn` near the limit — and
  `{:error, {:quota_near_limit, details}}` refuses it.
  """
  @spec check(keyword()) :: {:ok, keyword()} | {:error, {:quota_near_limit, details()}}
  def check(opts) when is_list(opts) do
    policy = policy()

    if policy == :off or not CoordinatorDefaults.subject?(opts) do
      {:ok, opts}
    else
      case near_limit(opts) do
        nil -> {:ok, opts}
        details -> apply_policy(policy, details, opts)
      end
    end
  end

  defp apply_policy(:refuse, details, _opts) do
    Logger.warning("Sessions.LaunchGate: refused a coordinator launch — #{details.reason}")
    {:error, {:quota_near_limit, details}}
  end

  defp apply_policy(:warn, details, opts) do
    warning = describe(details)
    Logger.warning("Sessions.LaunchGate: launching anyway — #{warning}")
    {:ok, Keyword.put(opts, :launch_warning, warning)}
  end

  @doc """
  What Quota reports about the launch's account when it is near its limit, or
  `nil` — headroom, no reading, or a reading that could not be taken.
  """
  @spec near_limit(keyword()) :: details() | nil
  def near_limit(opts) do
    workspace = workspace(Keyword.get(opts, :workspace_id))

    with account_id when is_binary(account_id) <- account_id(opts),
         quota when not is_nil(quota) <- Quota.latest_for_provider(account_id, :claude),
         %{policy: policy} <- Quota.gate_policy(account_id, workspace),
         %{} = binding <- Gate.gating_window(quota, policy) do
      %{
        account_id: account_id,
        account: account_label(policy),
        window: binding.window,
        signal: binding.signal,
        status: binding.status,
        utilization: binding.utilization,
        threshold: binding.threshold,
        reason: Gate.hold_phrase(quota, policy)
      }
    else
      _ -> nil
    end
  rescue
    e -> unreadable(Exception.message(e))
  catch
    :exit, reason -> unreadable(inspect(reason))
  end

  defp unreadable(why) do
    Logger.warning(
      "Sessions.LaunchGate: could not read the quota (#{why}); launching without the check"
    )

    nil
  end

  @doc "The warning a launch near the limit carries (`Session.launch_warning`)."
  @spec describe(details()) :: String.t()
  def describe(details) do
    "the Claude account is near its quota limit (#{details.reason}) — this coordinator " <>
      "session spends from the same window the workers do"
  end

  @doc "The operator-facing message for a `:quota_near_limit` refusal."
  @spec describe_refusal(details()) :: String.t()
  def describe_refusal(details) do
    "the Claude account is near its quota limit (#{details.reason}) and coordinator " <>
      "launches are refused then — wait for the window to reset, or set `policy: :warn` " <>
      "in `config :wardmast, :sessions_launch_gate`"
  end

  # -- account -----------------------------------------------------------------

  defp account_id(opts) do
    case Keyword.get(opts, :account) do
      ref when is_binary(ref) and ref != "" -> named_account_id(ref)
      _ -> metered_account_id(Keyword.get(opts, :workspace_id))
    end
  end

  # The account the session's spend is metered under — the hop
  # `Wardmast.Sessions.UsageIngest` takes for it: the workspace's Claude link,
  # else (a cross-workspace session, or an unlinked workspace) the install-wide
  # account a workspace-less spawn is metered under, read without minting one.
  defp metered_account_id(workspace_id) do
    Quota.account_id(workspace_id, :claude) || Resolver.install_account_id(:claude)
  end

  # A bare slug is a Claude one — the same qualification
  # `Wardmast.Sessions.AccountCredentials` applies. An unknown ref is not this
  # gate's to refuse: the launch's own account resolution says why.
  defp named_account_id(ref) do
    lookup = if String.contains?(ref, ":") or uuid?(ref), do: ref, else: "claude:" <> ref

    case Accounts.get_account(lookup) do
      {:ok, %ProviderAccount{id: id}} -> id
      _ -> nil
    end
  end

  defp uuid?(ref), do: match?({:ok, _}, Ecto.UUID.cast(ref))

  defp account_label({%ProviderAccount{provider: provider, slug: slug}, _workspace})
       when is_binary(slug),
       do: "#{provider}:#{slug}"

  defp account_label(_policy), do: nil

  defp workspace(id) when is_binary(id) and id != "" do
    case Ash.get(Workspace, id) do
      {:ok, %Workspace{} = workspace} -> workspace
      _ -> nil
    end
  end

  defp workspace(_id), do: nil
end
