defmodule WardmastWeb.FirstRunLive do
  @moduledoc """
  The first-run wizard at `/welcome` (PKG 11): workspace → repo → tracker →
  provider → first ticket.

  The dashboard (`/`) leads an installation with no workspace here
  (`Wardmast.FirstRun.redirect?/0`); once the wizard is finished or skipped it
  does not come back by itself, and `/settings` links to reopen it. An
  installation that already has a workspace is never redirected.

  ## Every step is an existing action

  Nothing here is a parallel implementation, so each step carries the
  authorization of the page it borrows from (the `live_session`'s dashboard
  login, plus the loopback gate the Providers page puts on a provider login):

    * workspace — `Ash.create(Workspace, …)`, as `/workspaces` does;
    * repo — `Wardmast.FirstRun.detect_repo/1` to inspect, then the
      `:patch_config` write `/workspaces/:id`'s repo-paths section uses;
    * tracker — the workspace page's own `SecretsComponent` (write-only secret
      vault) and `TrackerConfigComponent` (fields, connection test, GitHub/GitLab
      device flow), embedded unchanged. A secret value only ever travels in that
      component's form, filtered from logs by `:phoenix, :filter_parameters`, and
      is never assigned or rendered;
    * provider — `Wardmast.Agents.CliDetection` (PKG 12), `Wardmast.Accounts`
      and the login relay `Wardmast.Accounts.Logins` (`start/2`, `relay_paste/2`);
    * ticket — `Wardmast.Tasks.Create`, the one create path, then
      `:promote_to_ready`.

  ## Resuming without duplicates

  Progress is derived from what each step wrote, never from a wizard-private
  copy: leaving and coming back shows the workspace, the registered repo, the
  tracker type, the connected provider and the ticket that already exist.
  Creating the same workspace name, the same repo or the same provider account
  again reuses it; a repeated ticket title is refused by `Tasks.Create`'s dedup.

  ## No surprise spend

  Filing the ticket leaves it in Backlog. Moving it to Ready — which is what lets
  the scheduler start a run — is a separate, explicit confirmation that says a
  run uses provider quota.
  """
  use WardmastWeb, :live_view

  alias Wardmast.Accounts
  alias Wardmast.Accounts.Logins
  alias Wardmast.Agents.CliDetection
  alias Wardmast.FirstRun
  alias Wardmast.Tasks.Create
  alias Wardmast.Tasks.Issue
  alias Wardmast.Tasks.Workspace
  alias WardmastWeb.CoreComponents.Core
  alias WardmastWeb.CoreComponents.Domain
  alias WardmastWeb.CoreComponents.Forms
  alias WardmastWeb.TaskForm
  alias WardmastWeb.WorkspaceDetail
  alias WardmastWeb.WorkspaceDetail.Shared

  require Ash.Query

  @steps ~w(workspace repo tracker provider ticket)
  @provider_slug "default"
  @terminal_login ~w(succeeded failed timed_out cancelled)a

  @impl true
  def mount(_params, _session, socket) do
    live? = connected?(socket)
    topic = "first-run-login:" <> Ash.UUID.generate()
    if live?, do: Phoenix.PubSub.subscribe(Wardmast.PubSub, topic)

    {:ok,
     socket
     |> assign(:page_title, "Welcome")
     |> assign(:steps, @steps)
     |> assign(:workspace, nil)
     |> assign(:workspaces, [])
     |> assign(:step, "workspace")
     |> assign(:done, MapSet.new())
     |> assign(:workspace_error, nil)
     |> assign(:repo_info, nil)
     |> assign(:repo_error, nil)
     |> assign(:tracker_type, "none")
     |> assign(:tracker_error, nil)
     |> assign(:clis, nil)
     |> assign(:provider, nil)
     |> assign(:provider_error, nil)
     |> assign(:login, nil)
     |> assign(:login_topic, topic)
     |> assign(:tickets, [])
     |> assign(:ticket, nil)
     |> assign(:ticket_error, nil)
     |> assign(:ticket_dup, nil)
     |> assign(:confirm_run?, false)
     |> assign(:promoted?, false)}
  end

  # ---- navigation -----------------------------------------------------------

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      socket |> load_workspaces() |> select_workspace(params["workspace"]) |> refresh()

    requested = if params["step"] in @steps, do: params["step"]
    step = if socket.assigns.workspace, do: requested || landing_step(socket), else: "workspace"

    {:noreply, enter(socket, step)}
  end

  defp load_workspaces(socket) do
    assign(socket, :workspaces, Workspace |> Ash.Query.sort(name: :asc) |> Ash.read!())
  end

  # A workspace in the URL wins; otherwise keep the one already chosen; otherwise
  # a lone workspace is the obvious one (reopening the wizard on a one-workspace
  # install must not ask to create another).
  defp select_workspace(socket, id) when is_binary(id) do
    case Enum.find(socket.assigns.workspaces, &(&1.id == id)) do
      nil -> assign(socket, :workspace, nil)
      ws -> assign(socket, :workspace, ws)
    end
  end

  defp select_workspace(%{assigns: %{workspace: %Workspace{id: id}}} = socket, nil),
    do: select_workspace(socket, id)

  defp select_workspace(%{assigns: %{workspaces: [ws]}} = socket, nil),
    do: assign(socket, :workspace, ws)

  defp select_workspace(socket, nil), do: socket

  # Resume at the first step that has not been done. The tracker is optional
  # (`none` is a choice, not a gap), so it only attracts the landing when the
  # repo is in place and the operator has not chosen yet.
  defp landing_step(%{assigns: %{done: done}}) do
    Enum.find(@steps, "ticket", &(not MapSet.member?(done, &1)))
  end

  defp enter(socket, "provider" = step) do
    socket = assign(socket, :step, step)

    if socket.assigns.clis == nil and connected?(socket) do
      start_async(socket, :clis, fn -> CliDetection.detect_all() end)
    else
      socket
    end
  end

  defp enter(socket, step), do: assign(socket, :step, step)

  defp go(socket, step) do
    params =
      case socket.assigns.workspace do
        %Workspace{id: id} -> %{workspace: id, step: step}
        nil -> %{step: step}
      end

    push_patch(socket, to: ~p"/welcome?#{params}")
  end

  # ---- progress (derived, never stored) --------------------------------------

  defp refresh(%{assigns: %{workspace: nil}} = socket), do: assign(socket, :done, MapSet.new())

  defp refresh(%{assigns: %{workspace: ws}} = socket) do
    ws = Ash.get!(Workspace, ws.id)
    tickets = tickets_for(ws)
    connected = connected_providers()

    done =
      [
        {"workspace", true},
        {"repo", repo_paths(ws) != %{}},
        {"tracker", Shared.cfg(ws, ["tracker", "type"], "none") != "none"},
        {"provider", connected != []},
        {"ticket", tickets != []}
      ]
      |> Enum.filter(&elem(&1, 1))
      |> MapSet.new(&elem(&1, 0))

    socket
    |> assign(:workspace, ws)
    |> assign(:done, done)
    |> assign(:tracker_type, Shared.cfg(ws, ["tracker", "type"], "none"))
    |> assign(:tickets, tickets)
    |> assign(:ticket, socket.assigns.ticket || only_ticket(tickets))
  end

  defp repo_paths(ws) do
    case Shared.cfg(ws, ["repo_paths"]) do
      %{} = map -> map
      _ -> %{}
    end
  end

  defp repo_names(ws), do: ws |> repo_paths() |> Map.keys() |> Enum.sort()

  defp tickets_for(ws) do
    Issue
    |> Ash.Query.filter(workspace_id == ^ws.id)
    |> Ash.Query.sort(created_at: :desc)
    |> Ash.Query.limit(5)
    |> Ash.read!()
  end

  # Coming back to a workspace that holds exactly one ticket resumes at that
  # ticket (and its Ready confirmation); with more, the wizard does not guess.
  defp only_ticket([%Issue{} = issue]), do: issue
  defp only_ticket(_), do: nil

  defp connected_providers do
    for provider <- ~w(claude codex antigravity),
        match?(
          [%{outcome: :succeeded} | _],
          Logins.history(String.to_existing_atom(provider), @provider_slug, 1)
        ),
        do: provider
  end

  # ---- step 1: workspace ------------------------------------------------------

  @impl true
  def handle_event("create_workspace", %{"workspace" => params}, socket) do
    name = params["name"] |> to_string() |> String.trim()
    prefix = params["prefix"] |> to_string() |> String.trim()

    cond do
      name == "" ->
        {:noreply, assign(socket, :workspace_error, "Give the workspace a name.")}

      existing = Enum.find(socket.assigns.workspaces, &(&1.name == name)) ->
        # A second submit (or a resume) of the same name reuses, never duplicates.
        {:noreply,
         socket |> assign(:workspace, existing) |> assign(:workspace_error, nil) |> go("repo")}

      true ->
        attrs = %{name: name, prefix: if(prefix == "", do: "bd", else: prefix)}

        case Ash.create(Workspace, attrs) do
          {:ok, ws} ->
            {:noreply,
             socket |> assign(:workspace, ws) |> assign(:workspace_error, nil) |> go("repo")}

          {:error, err} ->
            {:noreply,
             assign(
               socket,
               :workspace_error,
               "Couldn't create the workspace: #{Shared.error_message(err)}. " <>
                 "Names and prefixes are short and plain, e.g. \"my-project\" / \"mp\"."
             )}
        end
    end
  end

  def handle_event("use_workspace", %{"id" => id}, socket) do
    {:noreply, socket |> select_workspace(id) |> refresh() |> go("repo")}
  end

  def handle_event("goto", %{"step" => step}, socket) when step in @steps,
    do: {:noreply, go(socket, step)}

  # ---- step 2: repo -----------------------------------------------------------

  def handle_event("detect_repo", %{"repo" => %{"path" => path}}, socket) do
    case FirstRun.detect_repo(path) do
      {:ok, info} ->
        {:noreply, assign(socket, repo_info: info, repo_error: nil)}

      {:error, message} ->
        {:noreply, assign(socket, repo_info: nil, repo_error: message)}
    end
  end

  def handle_event("add_repo", %{"repo" => %{"name" => name}}, socket) do
    name = String.trim(name || "")
    info = socket.assigns.repo_info
    ws = socket.assigns.workspace

    cond do
      info == nil ->
        {:noreply, assign(socket, :repo_error, "Check the path first.")}

      name == "" ->
        {:noreply, assign(socket, :repo_error, "Give the repo a name.")}

      true ->
        existing = repo_paths(ws)
        # Same name -> same entry: registering twice rewrites it, never adds a second.
        paths = Map.put(existing, name, info.path)

        case Shared.patch_config(ws, %{"repo_paths" => paths}, ["repo_paths"]) do
          {:ok, _ws} ->
            {:noreply,
             socket |> assign(repo_info: nil, repo_error: nil) |> refresh() |> go("tracker")}

          {:error, message} ->
            {:noreply,
             assign(
               socket,
               :repo_error,
               "Couldn't register the repo: #{message}. Your workspace is unchanged; fix the path and try again."
             )}
        end
    end
  end

  # ---- step 3: tracker --------------------------------------------------------

  def handle_event("choose_tracker", %{"type" => type}, socket) do
    if type in Workspace.valid_tracker_types() do
      case Shared.patch_config(socket.assigns.workspace, %{"tracker" => %{"type" => type}}, []) do
        {:ok, _ws} ->
          socket = socket |> assign(:tracker_error, nil) |> refresh()
          {:noreply, if(type == "none", do: go(socket, "provider"), else: socket)}

        {:error, message} ->
          {:noreply,
           assign(
             socket,
             :tracker_error,
             "Couldn't set the tracker: #{message}. Nothing else changed; pick it again or continue with none."
           )}
      end
    else
      {:noreply, socket}
    end
  end

  # ---- step 4: provider -------------------------------------------------------

  def handle_event("pick_provider", %{"provider" => provider}, socket) do
    {:noreply, assign(socket, provider: provider, provider_error: nil)}
  end

  def handle_event("recheck_clis", _params, socket) do
    {:noreply,
     socket
     |> assign(:clis, nil)
     |> start_async(:clis, fn -> CliDetection.detect_all() end)}
  end

  def handle_event("connect_provider", _params, socket) do
    with :ok <- authorize_login(socket),
         {:ok, cli} <- chosen_cli(socket),
         :ok <- cli_usable(cli),
         {:ok, account} <- ensure_account(socket.assigns.workspace, cli.provider),
         {:ok, login_id} <-
           Logins.start(account.id, started_by: "dashboard", topic: socket.assigns.login_topic),
         {:ok, snapshot} <- Logins.status(login_id) do
      {:noreply, assign(socket, login: %{id: login_id, snapshot: snapshot}, provider_error: nil)}
    else
      {:error, reason} ->
        {:noreply, assign(socket, provider_error: provider_error(reason, socket))}
    end
  end

  def handle_event("cancel_login", _params, socket) do
    with :ok <- authorize_login(socket), %{id: id} <- socket.assigns.login do
      _ = Logins.cancel(id)
    end

    {:noreply, socket}
  end

  def handle_event("paste_login", %{"login" => %{"code" => code}}, socket) do
    with :ok <- authorize_login(socket), %{id: id} = login <- socket.assigns.login do
      case Logins.relay_paste(id, code) do
        :ok ->
          {:noreply, assign(socket, :login, Map.put(login, :error, nil))}

        {:error, reason} ->
          {:noreply, assign(socket, :login, Map.put(login, :error, login_error(reason)))}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  # ---- step 5: first ticket ---------------------------------------------------

  def handle_event("file_ticket", %{"ticket" => params}, socket) do
    ws = socket.assigns.workspace
    title = TaskForm.trimmed(params["title"])

    cond do
      socket.assigns.ticket != nil ->
        {:noreply, socket}

      title == nil ->
        {:noreply, assign(socket, ticket_error: "Give the ticket a title.", ticket_dup: nil)}

      true ->
        attrs = %{
          title: title,
          workspace_id: ws.id,
          description: TaskForm.trimmed(params["description"]),
          acceptance: TaskForm.trimmed(params["acceptance"]),
          repo: TaskForm.trimmed(params["repo"]),
          issue_type: "feature"
        }

        {:noreply, start_async(socket, :file_ticket, fn -> run_create(attrs) end)}
    end
  end

  def handle_event("ask_run", _params, socket),
    do: {:noreply, assign(socket, :confirm_run?, true)}

  def handle_event("cancel_run", _params, socket),
    do: {:noreply, assign(socket, :confirm_run?, false)}

  # Only reachable through the confirmation panel, whose text says a run uses
  # provider quota. The ticket is never promoted by filing it.
  def handle_event("confirm_run", _params, %{assigns: %{ticket: %Issue{} = ticket}} = socket) do
    case Ash.update(ticket, %{}, action: :promote_to_ready) do
      {:ok, promoted} ->
        {:noreply, assign(socket, ticket: promoted, promoted?: true, confirm_run?: false)}

      {:error, err} ->
        {:noreply,
         assign(socket,
           confirm_run?: false,
           ticket_error: promote_error(err, ticket)
         )}
    end
  end

  def handle_event("confirm_run", _params, socket), do: {:noreply, socket}

  # ---- finishing --------------------------------------------------------------

  def handle_event("finish", _params, socket), do: leave(socket, &FirstRun.complete/0)
  def handle_event("skip", _params, socket), do: leave(socket, &FirstRun.skip/0)

  defp leave(socket, record) do
    case record.() do
      {:ok, _} ->
        {:noreply, push_navigate(socket, to: ~p"/")}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, "Couldn't record that. Your setup is saved; try again.")}
    end
  end

  # ---- async + pushes -----------------------------------------------------------

  @impl true
  def handle_async(:clis, {:ok, clis}, socket) do
    {:noreply, assign(socket, :clis, clis)}
  end

  def handle_async(:clis, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:clis, [])
     |> assign(:provider_error, "Couldn't look for the provider CLIs. Use Re-check to retry.")}
  end

  def handle_async(:file_ticket, {:ok, {:created, ticket, note}}, socket) do
    {:noreply,
     socket
     |> assign(ticket: ticket, ticket_error: note, ticket_dup: nil)
     |> refresh()}
  end

  def handle_async(:file_ticket, {:ok, {:duplicate, titles}}, socket),
    do: {:noreply, assign(socket, ticket_dup: titles, ticket_error: nil)}

  def handle_async(:file_ticket, {:ok, {:invalid, message}}, socket) do
    {:noreply,
     assign(socket,
       ticket_error: "The ticket wasn't filed: #{message}. Your earlier steps are intact.",
       ticket_dup: nil
     )}
  end

  def handle_async(:file_ticket, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket,
       ticket_error: "Filing the ticket crashed. Nothing was filed; try again.",
       ticket_dup: nil
     )}
  end

  @impl true
  def handle_info({:login_state, login_id, snapshot}, socket) do
    case socket.assigns.login do
      %{id: ^login_id} = login ->
        socket = assign(socket, :login, %{login | snapshot: snapshot})

        {:noreply, if(snapshot.status in @terminal_login, do: refresh(socket), else: socket)}

      _ ->
        {:noreply, socket}
    end
  end

  # The tracker components write through `Shared.apply_workspace/3`.
  def handle_info({:workspace_updated, ws}, socket),
    do: {:noreply, socket |> assign(:workspace, ws) |> refresh()}

  def handle_info({:workspace_flash, kind, message}, socket),
    do: {:noreply, put_flash(socket, kind, message)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  # ---- helpers ------------------------------------------------------------------

  defp run_create(attrs) do
    case Create.run(attrs, force: false) do
      {:ok, ticket, _warnings} -> {:created, ticket, nil}
      {:partial, ticket, [failure | _]} -> {:created, ticket, failure.message}
      {:duplicate, {:local_dup, matches}} -> {:duplicate, Enum.map(matches, &{&1.id, &1.title})}
      {:duplicate, _tracker_dup} -> {:duplicate, []}
      {:error, {_kind, message}} when is_binary(message) -> {:invalid, message}
      {:error, err} -> {:invalid, TaskForm.error_message(err)}
    end
  end

  defp promote_error(%Ash.Error.Invalid{errors: errors} = err, ticket) do
    if Enum.any?(errors, &match?(%{field: :acceptance}, &1)) do
      "Not moved to Ready: it needs acceptance criteria first. " <>
        "Add them on the ticket page (/tasks/#{ticket.id}), then move it from there."
    else
      "Not moved to Ready: #{TaskForm.error_message(err)}"
    end
  end

  defp promote_error(err, _ticket), do: "Not moved to Ready: #{TaskForm.error_message(err)}"

  # The same gate the Providers page applies to every login event: the operator
  # is the dashboard peer on this box.
  defp authorize_login(%{assigns: %{loopback?: false}}), do: {:error, :forbidden}
  defp authorize_login(_socket), do: :ok

  defp chosen_cli(%{assigns: %{provider: nil}}), do: {:error, :no_provider}

  defp chosen_cli(%{assigns: %{provider: provider, clis: clis}}) do
    case Enum.find(clis || [], &(&1.provider == provider)) do
      nil -> {:error, :no_provider}
      cli -> {:ok, cli}
    end
  end

  defp cli_usable(%{status: :missing} = cli), do: {:error, {:cli_missing, cli}}
  defp cli_usable(%{status: :outdated} = cli), do: {:error, {:cli_outdated, cli}}
  defp cli_usable(_cli), do: :ok

  # One `<provider>:default` account, reused on every retry, attached to the
  # workspace (attaching again is an update of the same link).
  defp ensure_account(workspace, provider) do
    ref = "#{provider}:#{@provider_slug}"

    account =
      case Accounts.get_account(ref) do
        {:ok, account} ->
          {:ok, account}

        {:error, _} ->
          Accounts.create_account(%{"provider" => provider, "slug" => @provider_slug})
      end

    with {:ok, account} <- account,
         {:ok, _link} <- Accounts.attach_workspace(workspace.id, provider, ref) do
      {:ok, account}
    end
  end

  defp provider_error(:forbidden, _socket),
    do:
      "Signing in to a provider is for the operator at this machine. " <>
        "Open the dashboard on the machine running Wardmast, or log in with `arb account login`."

  defp provider_error(:no_provider, _socket), do: "Pick a provider first."

  defp provider_error({:cli_missing, cli}, _socket),
    do: "#{cli.label} isn't installed. Run `#{cli.install_command}`, then press Re-check."

  defp provider_error({:cli_outdated, cli}, _socket),
    do:
      "#{cli.label} is too old (#{cli.detail}). Run `#{cli.upgrade_command}`, then press Re-check."

  defp provider_error(reason, _socket) when reason in [:unsupported, :disabled],
    do:
      "Dashboard login isn't available for this provider (#{reason}). " <>
        "Log in with its CLI, then continue."

  defp provider_error(:already_active, _socket),
    do: "A login is already running for this provider — finish or cancel it first."

  defp provider_error(other, _socket) when is_exception(other),
    do: "Couldn't connect the provider: #{Exception.message(other)}."

  defp provider_error(other, _socket), do: "Couldn't start the login: #{inspect(other)}."

  defp login_error(:not_awaiting_code), do: "The login is not waiting for a code."
  defp login_error(:invalid_input), do: "The code must be a single printable line."
  defp login_error(:relay_failed), do: "The code could not be delivered — try again."
  defp login_error(other), do: "Couldn't send the code: #{inspect(other)}"

  defp login_label(:starting), do: "Starting the provider CLI…"
  defp login_label(:awaiting_user), do: "Waiting for you to sign in"
  defp login_label(:verifying), do: "Verifying the login…"
  defp login_label(:succeeded), do: "Logged in"
  defp login_label(:failed), do: "Login failed"
  defp login_label(:timed_out), do: "Timed out"
  defp login_label(:cancelled), do: "Cancelled"
  defp login_label(_), do: "Working…"

  defp login_active?(%{snapshot: %{status: status}}), do: status not in @terminal_login
  defp login_active?(_), do: false

  defp step_label("workspace"), do: "Workspace"
  defp step_label("repo"), do: "Repo"
  defp step_label("tracker"), do: "Tracker"
  defp step_label("provider"), do: "Provider"
  defp step_label("ticket"), do: "First ticket"

  defp step_number(step), do: Enum.find_index(@steps, &(&1 == step)) + 1

  defp tracker_options, do: ["none" | Workspace.valid_tracker_types() -- ["none"]]

  defp cli_badge(:ok), do: {"Ready", "text-[var(--arb-live)]"}
  defp cli_badge(:unknown_version), do: {"Found", "text-[var(--arb-live)]"}
  defp cli_badge(:outdated), do: {"Needs upgrade", "text-[var(--arb-attention)]"}
  defp cli_badge(:missing), do: {"Not installed", "text-[var(--arb-fail-text)]"}

  # ---- render ---------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      banner_rev={@banner_rev}
      current_path={@current_path}
      quotas={@quotas}
      quota_on_exhaustion={@quota_on_exhaustion}
      open_epic_count={@open_epic_count}
      live={@live}
      coordinator_inbox={@coordinator_inbox}
      coordinator_outstanding_count={@coordinator_outstanding_count}
      coordinator_inbox_now={@coordinator_inbox_now}
    >
      <div id="first-run" data-step={@step} class="p-4 sm:p-6 max-w-3xl mx-auto flex flex-col gap-4">
        <Domain.index_header
          icon="hero-rocket-launch"
          title="Welcome to Wardmast"
          subtitle="Five short steps to your first ticket. Each saves as you go — leave any time and pick it up again from Settings."
        />

        <nav
          id="first-run-steps"
          aria-label="Setup steps"
          class="flex gap-1.5 overflow-x-auto pb-1 -mx-1 px-1"
        >
          <%= for step <- @steps do %>
            <button
              type="button"
              id={"step-tab-#{step}"}
              phx-click="goto"
              phx-value-step={step}
              disabled={@workspace == nil and step != "workspace"}
              data-done={to_string(MapSet.member?(@done, step))}
              aria-current={if(@step == step, do: "step")}
              class={[
                "shrink-0 inline-flex items-center gap-1.5 h-10 sm:h-8 px-3 rounded-[var(--radius-field)] border border-solid text-[12px] font-medium cursor-pointer transition-colors",
                "disabled:opacity-50 disabled:cursor-not-allowed",
                if(@step == step,
                  do: "border-[var(--text-title)] text-[var(--text-title)] bg-[var(--surface-card)]",
                  else:
                    "border-[var(--border-default)] text-[var(--text-body)] hover:border-[var(--text-label)]"
                )
              ]}
            >
              <Core.icon
                :if={MapSet.member?(@done, step)}
                name="hero-check-circle"
                size={14}
                color="var(--arb-live)"
              />
              <span :if={not MapSet.member?(@done, step)} class="tabular-nums">
                {step_number(step)}
              </span>
              {step_label(step)}
            </button>
          <% end %>
        </nav>

        <Core.panel id={"step-#{@step}"} title={"#{step_number(@step)}. #{step_label(@step)}"}>
          {step_body(assigns)}
        </Core.panel>

        <div class="flex flex-col-reverse gap-2 sm:flex-row sm:items-center sm:justify-between">
          <button
            type="button"
            id="first-run-skip"
            phx-click="skip"
            class="self-start text-[12px] text-[var(--arb-text-muted)] hover:text-[var(--text-title)] underline underline-offset-2 cursor-pointer min-h-10 sm:min-h-0"
          >
            Skip setup — I'll do it myself
          </button>
          <Core.button
            :if={@step != "ticket" and @workspace != nil and @step != "workspace"}
            id="first-run-next"
            type="button"
            phx-click="goto"
            phx-value-step={Enum.at(@steps, step_number(@step))}
            size="md"
          >
            {if MapSet.member?(@done, @step), do: "Next", else: "Skip this step"}
          </Core.button>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp step_body(%{step: "workspace"} = assigns), do: workspace_step(assigns)
  defp step_body(%{step: "repo"} = assigns), do: repo_step(assigns)
  defp step_body(%{step: "tracker"} = assigns), do: tracker_step(assigns)
  defp step_body(%{step: "provider"} = assigns), do: provider_step(assigns)
  defp step_body(%{step: "ticket"} = assigns), do: ticket_step(assigns)

  defp workspace_step(assigns) do
    ~H"""
    <div class="flex flex-col gap-4">
      <p class="m-0 text-[13px] text-[var(--text-body)]">
        A workspace groups your repos, tickets and settings. Most people need one.
      </p>

      <div :if={@workspaces != []} id="existing-workspaces" class="flex flex-col gap-2">
        <h3 class="m-0 text-[11px] uppercase tracking-wide text-[var(--text-label)]">
          Use one you already have
        </h3>
        <div
          :for={ws <- @workspaces}
          id={"existing-workspace-#{ws.id}"}
          class="flex items-center justify-between gap-3 rounded-[var(--radius-field)] border border-solid border-[var(--border-default)] px-3 py-2"
        >
          <span class="min-w-0 truncate text-[13px] text-[var(--text-title)]">{ws.name}</span>
          <Core.button
            type="button"
            size="sm"
            phx-click="use_workspace"
            phx-value-id={ws.id}
            id={"use-workspace-#{ws.id}"}
          >
            Use
          </Core.button>
        </div>
      </div>

      <.form
        for={to_form(%{"name" => "", "prefix" => ""}, as: :workspace)}
        id="workspace-form"
        phx-submit="create_workspace"
        class="flex flex-col gap-3"
      >
        <h3 class="m-0 text-[11px] uppercase tracking-wide text-[var(--text-label)]">
          Or create a new one
        </h3>
        <Forms.input
          id="workspace-name"
          name="workspace[name]"
          label="Name"
          value=""
          placeholder="my-project"
          mono={false}
          required
        />
        <Forms.input
          id="workspace-prefix"
          name="workspace[prefix]"
          label="Ticket prefix"
          value=""
          hint="short, goes in front of ticket ids; blank uses bd"
          placeholder="mp"
        />
        <p
          :if={@workspace_error}
          id="workspace-error"
          role="alert"
          class="m-0 text-[12px] text-[var(--arb-fail-text)]"
        >
          {@workspace_error}
        </p>
        <Core.button id="workspace-submit" type="submit" variant="primary" class="self-start">
          Create workspace
        </Core.button>
      </.form>
    </div>
    """
  end

  defp repo_step(assigns) do
    assigns = assign(assigns, :repos, repo_paths(assigns.workspace))

    ~H"""
    <div class="flex flex-col gap-4">
      <p class="m-0 text-[13px] text-[var(--text-body)]">
        Point Wardmast at a git checkout on this machine. Workers get their own worktree of it;
        your checkout is not changed.
      </p>

      <ul :if={@repos != %{}} id="registered-repos" class="m-0 p-0 list-none flex flex-col gap-1.5">
        <li
          :for={{name, entry} <- Enum.sort(@repos)}
          id={"registered-repo-#{name}"}
          class="flex flex-col sm:flex-row sm:items-center gap-1 sm:gap-3 rounded-[var(--radius-field)] border border-solid border-[var(--border-default)] px-3 py-2 text-[12px]"
        >
          <Core.icon name="hero-check-circle" size={14} color="var(--arb-live)" />
          <span class="font-medium text-[var(--text-title)]">{name}</span>
          <span class="min-w-0 break-all font-[family-name:var(--font-mono)] text-[var(--text-label)]">
            {Wardmast.Tasks.RepoConfig.repo_path_from_config(entry)}
          </span>
        </li>
      </ul>

      <.form
        for={to_form(%{"path" => ""}, as: :repo)}
        id="repo-detect-form"
        phx-submit="detect_repo"
        class="flex flex-col sm:flex-row gap-2 sm:items-end"
      >
        <div class="grow min-w-0">
          <Forms.input
            id="repo-path"
            name="repo[path]"
            label="Path to the checkout"
            value={(@repo_info && @repo_info.path) || ""}
            placeholder="~/dev/my-project"
            required
          />
        </div>
        <Core.button id="repo-detect-submit" type="submit">Check</Core.button>
      </.form>

      <p
        :if={@repo_error}
        id="repo-error"
        role="alert"
        class="m-0 text-[12px] text-[var(--arb-fail-text)]"
      >
        {@repo_error}
      </p>

      <.form
        :if={@repo_info}
        for={to_form(%{"name" => @repo_info.name}, as: :repo)}
        id="repo-add-form"
        phx-submit="add_repo"
        class="flex flex-col gap-3"
      >
        <dl
          id="repo-detected"
          class="m-0 grid grid-cols-1 sm:grid-cols-[9rem_minmax(0,1fr)] gap-x-4 gap-y-1.5 text-[12.5px] rounded-[var(--radius-field)] border border-solid border-[var(--border-default)] p-3"
        >
          <dt class="text-[var(--text-label)]">Remote</dt>
          <dd id="repo-remote" class="m-0 break-all font-[family-name:var(--font-mono)]">
            {@repo_info.remote || "none — local only"}
          </dd>
          <dt class="text-[var(--text-label)]">Default branch</dt>
          <dd id="repo-branch" class="m-0 font-[family-name:var(--font-mono)]">
            {@repo_info.default_branch}
          </dd>
          <dt class="text-[var(--text-label)]">Toolchain file</dt>
          <dd id="repo-toolchain" class="m-0 font-[family-name:var(--font-mono)]">
            {@repo_info.toolchain_file || "none found"}
          </dd>
        </dl>
        <Forms.input
          id="repo-name"
          name="repo[name]"
          label="Name"
          value={@repo_info.name}
          hint="what tickets call this repo"
          required
        />
        <Core.button id="repo-add-submit" type="submit" variant="primary" class="self-start">
          Add repo
        </Core.button>
      </.form>
    </div>
    """
  end

  defp tracker_step(assigns) do
    assigns = assign(assigns, :options, tracker_options())

    ~H"""
    <div class="flex flex-col gap-4">
      <p class="m-0 text-[13px] text-[var(--text-body)]">
        Mirror tickets to a tracker you already use, or keep them in Wardmast alone.
        You can change this any time in the workspace settings.
      </p>

      <div id="tracker-choices" class="flex flex-wrap gap-2">
        <button
          :for={type <- @options}
          type="button"
          id={"tracker-choice-#{type}"}
          phx-click="choose_tracker"
          phx-value-type={type}
          aria-pressed={to_string(@tracker_type == type)}
          class={[
            "inline-flex items-center justify-center h-11 sm:h-9 px-4 rounded-[var(--radius-field)] border border-solid text-[13px] font-medium cursor-pointer transition-colors",
            if(@tracker_type == type,
              do: "border-[var(--text-title)] text-[var(--text-title)] bg-[var(--surface-card)]",
              else:
                "border-[var(--border-default)] text-[var(--text-body)] hover:border-[var(--text-label)]"
            )
          ]}
        >
          {if type == "none", do: "None — Wardmast only", else: String.capitalize(type)}
        </button>
      </div>

      <p
        :if={@tracker_error}
        id="tracker-error"
        role="alert"
        class="m-0 text-[12px] text-[var(--arb-fail-text)]"
      >
        {@tracker_error}
      </p>

      <div :if={@tracker_type != "none"} id="tracker-credentials" class="flex flex-col gap-4">
        <p class="m-0 text-[12px] text-[var(--text-label)]">
          Store the tracker's token as a secret (write-only: it is encrypted and never shown
          again), then pick it as the credential and test the connection.
        </p>
        <.live_component
          module={WorkspaceDetail.SecretsComponent}
          id="secrets-section"
          section="secrets"
          workspace={@workspace}
        />
        <.live_component
          module={WorkspaceDetail.TrackerConfigComponent}
          id="tracker-config"
          workspace={@workspace}
          type_preview={@tracker_type}
        />
      </div>
    </div>
    """
  end

  defp provider_step(assigns) do
    ~H"""
    <div class="flex flex-col gap-4">
      <p class="m-0 text-[13px] text-[var(--text-body)]">
        Workers run on a provider's CLI under your own login. Pick one and sign in.
      </p>

      <p :if={@clis == nil} id="clis-loading" class="m-0 text-[12px] text-[var(--text-label)]">
        Looking for provider CLIs…
      </p>

      <div :if={@clis != nil} id="provider-choices" class="flex flex-col gap-2">
        <label
          :for={cli <- @clis}
          id={"provider-#{cli.provider}"}
          data-status={cli.status}
          class={[
            "flex flex-col gap-1 rounded-[var(--radius-field)] border border-solid px-3 py-2.5 cursor-pointer",
            if(@provider == cli.provider,
              do: "border-[var(--text-title)] bg-[var(--surface-card)]",
              else: "border-[var(--border-default)]"
            )
          ]}
        >
          <span class="flex items-center gap-2">
            <input
              type="radio"
              name="provider"
              value={cli.provider}
              checked={@provider == cli.provider}
              phx-click="pick_provider"
              phx-value-provider={cli.provider}
              class="size-4"
            />
            <span class="text-[13px] font-medium text-[var(--text-title)]">{cli.label}</span>
            <span class={["ml-auto text-[12px]", elem(cli_badge(cli.status), 1)]}>
              {elem(cli_badge(cli.status), 0)}
            </span>
          </span>
          <span
            :if={cli.status in [:missing, :outdated]}
            class="flex flex-col gap-1 text-[12px] text-[var(--text-label)]"
          >
            <span>
              {if cli.status == :missing,
                do: "Install it, then press Re-check:",
                else: "Upgrade it, then press Re-check:"}
            </span>
            <code
              id={"provider-command-#{cli.provider}"}
              class="block select-all break-all font-[family-name:var(--font-mono)] text-[var(--text-body)]"
            >
              {if cli.status == :missing, do: cli.install_command, else: cli.upgrade_command}
            </code>
          </span>
        </label>
      </div>

      <div class="flex flex-col sm:flex-row gap-2">
        <Core.button
          id="provider-connect"
          type="button"
          variant="primary"
          phx-click="connect_provider"
          disabled={@provider == nil or login_active?(@login)}
        >
          Connect
        </Core.button>
        <Core.button id="provider-recheck" type="button" phx-click="recheck_clis" variant="ghost">
          Re-check
        </Core.button>
      </div>

      <p
        :if={@provider_error}
        id="provider-error"
        role="alert"
        class="m-0 text-[12px] text-[var(--arb-fail-text)]"
      >
        {@provider_error}
      </p>

      <section
        :if={@login && @login.snapshot}
        id="login-panel"
        data-status={@login.snapshot.status}
        class="flex flex-col gap-3 rounded-[var(--radius-field)] border border-solid border-[var(--border-default)] p-3"
      >
        <div class="flex flex-wrap items-center gap-2">
          <span
            id="login-status"
            role="status"
            class="text-[13px] font-medium text-[var(--text-title)]"
          >
            {login_label(@login.snapshot.status)}<span :if={
              @login.snapshot.reason && @login.snapshot.status != :succeeded
            }> — {@login.snapshot.reason}</span>
          </span>
          <Core.button
            :if={login_active?(@login)}
            id="login-cancel"
            type="button"
            phx-click="cancel_login"
            variant="ghost"
            size="sm"
            class="ml-auto"
          >
            Cancel
          </Core.button>
        </div>

        <p
          :if={Map.get(@login, :error)}
          id="login-error"
          role="alert"
          class="m-0 text-[12px] text-[var(--arb-fail-text)]"
        >
          {Map.get(@login, :error)}
        </p>

        <div :if={@login.snapshot.status == :awaiting_user} class="flex flex-col gap-3">
          <a
            :if={@login.snapshot.url}
            id="login-open"
            href={@login.snapshot.url}
            target="_blank"
            rel="noopener noreferrer"
            class="inline-flex items-center justify-center gap-1.5 h-11 sm:h-9 px-4 rounded-[var(--radius-field)] bg-[var(--text-title)] text-[var(--surface-panel)] text-[13px] font-medium hover:opacity-90"
          >
            <Core.icon name="hero-arrow-top-right-on-square" size={14} /> Open sign-in page
          </a>
          <code
            :if={@login.snapshot.device_code}
            id="login-device-code"
            class="block select-all break-all text-[22px] tracking-[0.15em] font-[family-name:var(--font-mono)] text-[var(--text-title)] px-3 py-2 rounded-[var(--radius-field)] border border-solid border-[var(--border-default)]"
          >
            {@login.snapshot.device_code}
          </code>
          <.form
            :if={@login.snapshot.needs_paste?}
            for={to_form(%{"code" => ""}, as: :login)}
            id="login-paste-form"
            phx-submit="paste_login"
            autocomplete="off"
            class="flex flex-col sm:flex-row gap-2 sm:items-end"
          >
            <div class="grow min-w-0">
              <.input
                name="login[code]"
                id="login-paste-code"
                type="password"
                value=""
                label="Code from the sign-in page"
                autocomplete="off"
                required
              />
            </div>
            <Core.button id="login-paste-submit" type="submit" variant="primary" size="sm">
              Submit
            </Core.button>
          </.form>
        </div>
      </section>
    </div>
    """
  end

  defp ticket_step(assigns) do
    assigns = assign(assigns, :repos, repo_names(assigns.workspace))

    ~H"""
    <div class="flex flex-col gap-4">
      <div :if={@ticket == nil} class="flex flex-col gap-4">
        <p class="m-0 text-[13px] text-[var(--text-body)]">
          File a small first ticket. It lands in <strong>Backlog</strong>
          and nothing runs until you say so.
        </p>
        <p
          :if={length(@tickets) > 1}
          id="existing-tickets-note"
          class="m-0 text-[12px] text-[var(--text-label)]"
        >
          This workspace already has tickets; you can finish now or file another.
        </p>

        <.form
          for={
            to_form(%{"title" => "", "description" => "", "acceptance" => "", "repo" => ""},
              as: :ticket
            )
          }
          id="ticket-form"
          phx-submit="file_ticket"
          class="flex flex-col gap-3"
        >
          <Forms.input
            id="ticket-title"
            name="ticket[title]"
            label="Title"
            value=""
            placeholder="Add a README section on how to run the tests"
            mono={false}
            required
          />
          <Forms.textarea
            id="ticket-description"
            name="ticket[description]"
            label="Description (optional)"
            value=""
          />
          <Forms.textarea
            id="ticket-acceptance"
            name="ticket[acceptance]"
            label="Acceptance criteria"
            value=""
          />
          <Forms.select
            :if={@repos != []}
            id="ticket-repo"
            name="ticket[repo]"
            label="Repo"
            options={Enum.map(@repos, &{&1, &1})}
            value={List.first(@repos)}
          />
          <Core.button id="ticket-submit" type="submit" variant="primary" class="self-start">
            File ticket
          </Core.button>
        </.form>

        <div
          :if={@ticket_dup}
          id="ticket-duplicate"
          role="alert"
          class="text-[12px] text-[var(--arb-attention)]"
        >
          A ticket like this already exists{if @ticket_dup != [], do: ":"}
          <.link :for={{id, title} <- @ticket_dup} navigate={~p"/tasks/#{id}"} class="underline block">
            {id} — {title}
          </.link>
        </div>
      </div>

      <div :if={@ticket} id="ticket-filed" class="flex flex-col gap-3">
        <p class="m-0 text-[13px] text-[var(--text-body)]">
          <Core.icon name="hero-check-circle" size={14} color="var(--arb-live)" /> Filed
          <.link navigate={~p"/tasks/#{@ticket.id}"} id="ticket-link" class="underline">
            {@ticket.id}
          </.link>
          — {@ticket.title}
        </p>
        <p
          id="ticket-state"
          data-state={@ticket.state}
          class="m-0 text-[12px] text-[var(--text-label)]"
        >
          {if @ticket.state == :backlog,
            do: "It's in Backlog. Nothing has been started.",
            else: "It's #{@ticket.state}."}
        </p>

        <div :if={@ticket.state == :backlog and not @confirm_run?}>
          <Core.button id="ticket-ask-run" type="button" phx-click="ask_run">
            Move to Ready…
          </Core.button>
        </div>

        <div
          :if={@confirm_run?}
          id="run-confirm"
          role="alertdialog"
          aria-labelledby="run-confirm-title"
          class="flex flex-col gap-3 rounded-[var(--radius-field)] border border-solid border-[var(--arb-attention)] p-3"
        >
          <p id="run-confirm-title" class="m-0 text-[13px] text-[var(--text-title)]">
            Moving this to Ready lets Wardmast start a worker on it.
            <strong>A run uses your provider quota.</strong>
          </p>
          <div class="flex flex-col sm:flex-row gap-2">
            <Core.button
              id="run-confirm-yes"
              type="button"
              variant="attention"
              phx-click="confirm_run"
            >
              Yes — start a run and use quota
            </Core.button>
            <Core.button id="run-confirm-no" type="button" variant="ghost" phx-click="cancel_run">
              Not now
            </Core.button>
          </div>
        </div>
      </div>

      <p
        :if={@ticket_error}
        id="ticket-error"
        role="alert"
        class="m-0 text-[12px] text-[var(--arb-fail-text)]"
      >
        {@ticket_error}
      </p>

      <div class="flex flex-col sm:flex-row gap-2">
        <Core.button id="first-run-finish" type="button" variant="primary" phx-click="finish">
          Finish setup
        </Core.button>
      </div>
    </div>
    """
  end
end
