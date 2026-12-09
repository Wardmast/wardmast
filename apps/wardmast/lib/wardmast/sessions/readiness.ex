defmodule Wardmast.Sessions.Readiness do
  @moduledoc """
  The first-run readiness preflight (bd-c18nyt, hosted-coordinator G2): what has
  to be true on this host before a coordinator session can launch and keep
  running, each with a status and — when it is not a pass — the fix. `/sessions`
  and the session dock show it in place of a bare "No coordinator sessions yet".

  `report/1` answers, server-side (the CLI may be on another machine):

    * `:tmux` — `tmux` is installed (a session lives in a tmux window; the
      account login relay runs in one too). `Wardmast.Accounts.LoginRunner.tmux_diagnosis/1`,
      the same probe `arb server doctor` reports, supplies the text.
    * `:provider_cli` — at least one provider CLI (`claude`, `agy`, …) resolves
      on the server's PATH.
    * `:account` — at least one provider account is connected: not soft-deleted,
      merged away or parked.
    * `:workspace` — a workspace exists (`Wardmast.FirstRun.workspace_exists?/0`).
    * `:boot_start` — Wardmast starts without a login: on Linux the
      `wardmast.service` user unit is installed **and** `loginctl` linger is on;
      on macOS the `com.wardmast.server` LaunchAgent is installed. This is
      advisory (`:warn`, never `:fail`): a server started by hand works, it just
      stops when you log out.

  Statuses: `:pass`, `:warn` (advisory) and `:fail`. `ready?` is true when
  nothing is `:fail`.

  `hidden_providers` is `Wardmast.Sessions.LaunchProviders.hidden/2`: the
  providers the launch form leaves out because of a missing account or CLI, so
  the omission is explained rather than silent.

  Test seams (`opts`, all optional): `:find_executable` (as in
  `Wardmast.Sessions.LaunchProviders`), `:os` (`:os.type/0`),
  `:service_installed?` (0-arity), `:linger` (0-arity, `:enabled | :disabled |
  :unknown`). The same keys may be set under `config :wardmast, :readiness_opts`
  (a LiveView runs in its own process, which cannot see a test's stub); an
  explicit argument wins.
  """

  alias Wardmast.Accounts
  alias Wardmast.Accounts.LoginRunner
  alias Wardmast.Accounts.ProviderAccount
  alias Wardmast.FirstRun
  alias Wardmast.Release.InstallKind
  alias Wardmast.Sessions.LaunchProviders
  alias Wardmast.Sessions.Provider
  alias Wardmast.Sessions.Session
  alias Wardmast.Worker.ReleaseEnv

  @type status :: :pass | :warn | :fail
  @type item :: %{
          id: :tmux | :provider_cli | :account | :workspace | :boot_start,
          label: String.t(),
          status: status(),
          detail: String.t(),
          fix: String.t() | nil
        }
  @type t :: %{
          items: [item()],
          hidden_providers: [LaunchProviders.hidden()],
          ready?: boolean()
        }

  @spec report(keyword()) :: t()
  def report(opts \\ []) do
    opts = Keyword.merge(Application.get_env(:wardmast, :readiness_opts, []), opts)

    items = [
      tmux(opts),
      provider_cli(opts),
      account(),
      workspace(),
      boot_start(opts)
    ]

    %{
      items: items,
      hidden_providers: LaunchProviders.hidden(nil, opts),
      ready?: Enum.all?(items, &(&1.status != :fail))
    }
  end

  # ---- items ---------------------------------------------------------------

  defp tmux(opts) do
    diagnosis =
      LoginRunner.tmux_diagnosis(
        find_executable: &LaunchProviders.find_executable(&1, opts),
        probe_version: false
      )

    case diagnosis do
      %{available: true} ->
        item(:tmux, "tmux installed", :pass, "tmux is on the server's PATH.")

      %{available: false, message: message, fix: fix} ->
        item(:tmux, "tmux installed", :fail, message <> ".", fix)
    end
  end

  defp provider_cli(opts) do
    found =
      for exe <- executables(), LaunchProviders.find_executable(exe, opts) != nil, do: exe

    case found do
      [] ->
        item(
          :provider_cli,
          "Provider CLI on PATH",
          :fail,
          "None of #{format_list(executables())} is on the server's PATH.",
          "Install a provider CLI (for example `npm install -g @anthropic-ai/claude-code`) " <>
            "so it is on the server's PATH, then restart Wardmast if you changed the PATH. " <>
            "Install commands are on the Providers page (/providers)."
        )

      found ->
        item(:provider_cli, "Provider CLI on PATH", :pass, "Found #{format_list(found)}.")
    end
  end

  defp account do
    if connected_account?() do
      item(:account, "Provider account connected", :pass, "A provider account is connected.")
    else
      item(
        :account,
        "Provider account connected",
        :fail,
        "No provider account is connected.",
        "Connect an account on the Providers page (/providers)."
      )
    end
  end

  defp workspace do
    if FirstRun.workspace_exists?() do
      item(:workspace, "Workspace exists", :pass, "At least one workspace is set up.")
    else
      item(
        :workspace,
        "Workspace exists",
        :fail,
        "No workspace exists yet.",
        "Create a workspace: walk the first-run wizard (/welcome) or add one on the " <>
          "Workspaces page (/workspaces)."
      )
    end
  end

  defp boot_start(opts) do
    label = "Starts without a login"
    installed? = Keyword.get_lazy(opts, :service_installed?, &InstallKind.service_managed?/0)

    case os_family(Keyword.get_lazy(opts, :os, &:os.type/0)) do
      :darwin -> darwin_boot_start(label, installed?)
      :linux -> linux_boot_start(label, installed?, opts)
      _other -> item(:boot_start, label, :pass, "Not applicable on this OS.")
    end
  end

  defp darwin_boot_start(label, installed?) do
    if resolve(installed?),
      do: item(:boot_start, label, :pass, "The Wardmast LaunchAgent is installed."),
      else:
        item(
          :boot_start,
          label,
          :warn,
          "No Wardmast LaunchAgent is installed: Wardmast stops when you log out.",
          "Run `arb install service` to install the LaunchAgent."
        )
  end

  defp linux_boot_start(label, installed?, opts) do
    if resolve(installed?) do
      case resolve(Keyword.get(opts, :linger, &linger/0)) do
        :enabled ->
          item(
            :boot_start,
            label,
            :pass,
            "The wardmast.service user unit is installed and linger is on."
          )

        :disabled ->
          item(
            :boot_start,
            label,
            :warn,
            "Linger is off: the service stops when you log out and starts only at login.",
            "Run `loginctl enable-linger $USER` (or `arb install service`, which does it)."
          )

        _unknown ->
          item(
            :boot_start,
            label,
            :warn,
            "Could not read the linger setting (loginctl is unavailable).",
            "Run `loginctl enable-linger $USER` once, or `arb install service`."
          )
      end
    else
      item(
        :boot_start,
        label,
        :warn,
        "No wardmast.service user unit is installed: Wardmast stops when you log out.",
        "Run `arb install service` to install the unit and enable linger."
      )
    end
  end

  # ---- helpers -------------------------------------------------------------

  defp item(id, label, status, detail, fix \\ nil),
    do: %{id: id, label: label, status: status, detail: detail, fix: fix}

  defp resolve(fun) when is_function(fun, 0), do: fun.()
  defp resolve(value), do: value

  defp os_family({:unix, :darwin}), do: :darwin
  defp os_family({:unix, :linux}), do: :linux
  defp os_family(_), do: :other

  defp format_list(names), do: Enum.map_join(names, ", ", &"`#{&1}`")

  defp executables do
    for key <- Session.providers(),
        exe = optional(Provider.adapter(key), :executable),
        do: exe
  end

  defp connected_account? do
    providers =
      for key <- Session.providers(),
          provider = optional(Provider.adapter(key), :account_provider),
          do: provider

    Enum.any?(providers, fn provider ->
      Enum.any?(Accounts.list_accounts(provider: provider), &usable?/1)
    end)
  end

  defp usable?(%ProviderAccount{enabled: true, deleted_at: nil, merged_into_id: nil}), do: true
  defp usable?(_), do: false

  # `loginctl show-user` is the unprivileged read; a host without logind (or
  # without loginctl) is `:unknown` rather than a false `:disabled`. The binary
  # is a PATH lookup of the literal "loginctl" and the user is the server's own
  # `$USER`; nothing from a request reaches either.
  # sobelow_skip ["CI.System"]
  defp linger do
    user = System.get_env("USER") || System.get_env("LOGNAME")

    with user when is_binary(user) and user != "" <- user,
         exe when is_binary(exe) <- System.find_executable("loginctl"),
         {out, 0} <-
           ReleaseEnv.cmd(exe, ["show-user", user, "--property=Linger", "--value"],
             stderr_to_stdout: true
           ) do
      case String.trim(out) do
        "yes" -> :enabled
        "no" -> :disabled
        _ -> :unknown
      end
    else
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  # An adapter may omit any of the optional callbacks (as in `LaunchProviders`).
  defp optional(adapter, callback) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, callback, 0),
      do: apply(adapter, callback, [])
  end
end
