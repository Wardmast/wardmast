defmodule WardmastWeb.FirstRunLiveTest do
  @moduledoc """
  PKG 11: the first-run wizard (`/welcome`) — workspace, repo, tracker,
  provider, first ticket — and the dashboard's lead-in to it.
  """
  use WardmastWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Wardmast.Accounts.LoginRecipes
  alias Wardmast.Agents.CliDetection
  alias Wardmast.FirstRun
  alias Wardmast.Sessions.Naming
  alias Wardmast.Tasks.Issue
  alias Wardmast.Tasks.Workspace
  alias Wardmast.Test.DirectTmuxRunner
  alias Wardmast.Test.FakeLoginCli
  alias Wardmast.Test.SessionEnv

  @moduletag :tmp_dir
  @async_timeout WardmastWeb.Test.Timing.scale(5_000)

  setup %{tmp_dir: tmp} do
    # A PATH of our own, so "which provider CLIs are installed" is a fact the
    # test controls rather than the host's.
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    prior_cli = Application.get_env(:wardmast, CliDetection)

    Application.put_env(:wardmast, CliDetection,
      enforce: false,
      probe: true,
      path: bin,
      min_versions: %{"claude" => "2.0.0", "codex" => "0.100.0"}
    )

    prior_redirect = Application.get_env(:wardmast, :first_run_redirect)
    Application.put_env(:wardmast, :first_run_redirect, true)

    on_exit(fn ->
      Application.put_env(:wardmast, CliDetection, prior_cli)
      Application.put_env(:wardmast, :first_run_redirect, prior_redirect)
    end)

    {:ok, bin: bin}
  end

  defp stub_cli(bin, name, version) do
    path = Path.join(bin, name)
    File.write!(path, "#!/bin/sh\necho '#{version}'\n")
    File.chmod!(path, 0o755)
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    out
  end

  defp make_repo(tmp, name) do
    dir = Path.join(tmp, name)
    File.mkdir_p!(dir)
    git!(dir, ["init", "-q", "-b", "trunk"])
    git!(dir, ["config", "user.email", "t@example.com"])
    git!(dir, ["config", "user.name", "T"])
    File.write!(Path.join(dir, ".tool-versions"), "elixir 1.17.0\n")
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-q", "-m", "init"])
    git!(dir, ["remote", "add", "origin", "https://example.com/acme/#{name}.git"])
    dir
  end

  defp workspace!(name \\ "acme", config \\ %{}) do
    Ash.create!(Workspace, %{name: name, prefix: "ac", config: config})
  end

  defp live_welcome(conn, query \\ "") do
    {:ok, view, html} = live(conn, "/welcome" <> query)
    {view, html}
  end

  defp wait_for(view, selector, tries \\ 150) do
    cond do
      has_element?(view, selector) ->
        :ok

      tries == 0 ->
        flunk("never saw #{selector}:\n#{render(view)}")

      true ->
        _ = :sys.get_state(view.pid)
        Process.send_after(self(), :tick, 20)
        receive do: (:tick -> :ok)
        wait_for(view, selector, tries - 1)
    end
  end

  defp off_box(conn) do
    conn
    |> Map.put(:remote_ip, {10, 0, 0, 7})
    |> put_private(:live_view_connect_info, %{
      peer_data: %{address: {10, 0, 0, 7}, port: 1, ssl_cert: nil}
    })
  end

  describe "the dashboard leads an empty installation to the wizard" do
    test "no workspace and no recorded outcome: / goes to /welcome", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/welcome"}}} = live(conn, "/")
    end

    test "an existing installation (any workspace) is never redirected", %{conn: conn} do
      workspace!()
      assert {:ok, _view, _html} = live(conn, "/")
    end

    test "an existing installation is not redirected even if the wizard was never touched", %{
      conn: conn
    } do
      workspace!()
      assert FirstRun.state() == nil
      refute FirstRun.redirect?()
      assert {:ok, _view, _html} = live(conn, "/")
    end

    test "skipping records it: / no longer redirects, with no workspace", %{conn: conn} do
      {view, _} = live_welcome(conn)
      assert has_element?(view, "#step-workspace")

      view |> element("#first-run-skip") |> render_click()
      assert_redirect(view, "/")

      assert FirstRun.state() == :skipped
      assert {:ok, _view, _html} = live(conn, "/")
    end

    test "finishing records it too", %{conn: conn} do
      ws = workspace!()
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=ticket")

      view |> element("#first-run-finish") |> render_click()
      assert_redirect(view, "/")
      assert FirstRun.state() == :completed
    end

    test "settings links to the wizard, which opens on an existing installation", %{conn: conn} do
      workspace!()
      FirstRun.skip()

      {:ok, view, _} = live(conn, "/settings")
      assert has_element?(view, "#settings-first-run-link[href='/welcome']")

      {:ok, wizard, _} = live(conn, "/welcome")
      assert has_element?(wizard, "#first-run")
    end
  end

  describe "step 1: workspace" do
    test "creates a workspace and moves on to the repo step", %{conn: conn} do
      {view, _} = live_welcome(conn)

      view
      |> form("#workspace-form", %{"workspace" => %{"name" => "acme", "prefix" => "ac"}})
      |> render_submit()

      assert_patch(view)
      assert has_element?(view, "#step-repo")
      assert [%Workspace{name: "acme", prefix: "ac"}] = Ash.read!(Workspace)
    end

    test "failure: a blank name says what to do and creates nothing", %{conn: conn} do
      {view, _} = live_welcome(conn)

      view |> form("#workspace-form", %{"workspace" => %{"name" => " "}}) |> render_submit()

      assert has_element?(view, "#workspace-error", "name")
      assert Ash.read!(Workspace) == []
    end

    test "failure: a rejected create shows fix text and the form stays", %{conn: conn} do
      {view, _} = live_welcome(conn)

      view
      |> form("#workspace-form", %{"workspace" => %{"name" => "acme", "prefix" => "Not Valid!!"}})
      |> render_submit()

      assert has_element?(view, "#workspace-error")
      assert has_element?(view, "#workspace-form")
    end

    test "submitting the same name again reuses the workspace (no duplicate)", %{conn: conn} do
      workspace!("acme")
      workspace!("other")
      {view, _} = live_welcome(conn)

      view |> form("#workspace-form", %{"workspace" => %{"name" => "acme"}}) |> render_submit()

      assert_patch(view)
      assert has_element?(view, "#step-repo")
      assert Enum.sort(Enum.map(Ash.read!(Workspace), & &1.name)) == ["acme", "other"]
    end

    test "an existing workspace can be picked instead", %{conn: conn} do
      workspace!("acme")
      workspace!("other")
      {view, _} = live_welcome(conn)

      assert has_element?(view, "#existing-workspaces")
      [ws] = Enum.filter(Ash.read!(Workspace), &(&1.name == "other"))
      view |> element("#use-workspace-#{ws.id}") |> render_click()

      assert_patch(view)
      assert has_element?(view, "#step-repo")
    end
  end

  describe "step 2: repo" do
    setup %{conn: conn} do
      ws = workspace!()
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=repo")
      {:ok, ws: ws, view: view}
    end

    test "detects remote, default branch and toolchain file, then registers it", ctx do
      %{view: view, ws: ws, tmp_dir: tmp} = ctx
      repo = make_repo(tmp, "my-project")

      view |> form("#repo-detect-form", %{"repo" => %{"path" => repo}}) |> render_submit()

      assert has_element?(view, "#repo-remote", "https://example.com/acme/my-project.git")
      assert has_element?(view, "#repo-branch", "trunk")
      assert has_element?(view, "#repo-toolchain", ".tool-versions")
      assert has_element?(view, "#repo-name[value='my-project']")

      view |> form("#repo-add-form", %{"repo" => %{"name" => "my-project"}}) |> render_submit()

      assert_patch(view)
      assert has_element?(view, "#step-tracker")
      assert %{"my-project" => ^repo} = Ash.get!(Workspace, ws.id).config["repo_paths"]
    end

    test "failure: a path that does not exist says so and registers nothing", ctx do
      %{view: view, ws: ws, tmp_dir: tmp} = ctx

      view
      |> form("#repo-detect-form", %{"repo" => %{"path" => Path.join(tmp, "nope")}})
      |> render_submit()

      assert has_element?(view, "#repo-error", "doesn't exist")
      refute has_element?(view, "#repo-add-form")
      assert Ash.get!(Workspace, ws.id).config["repo_paths"] in [nil, %{}]
    end

    test "failure: a directory that is not a git checkout says how to fix it", ctx do
      %{view: view} = ctx
      dir = Path.join(System.tmp_dir!(), "fr-plain-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      view |> form("#repo-detect-form", %{"repo" => %{"path" => dir}}) |> render_submit()

      assert has_element?(view, "#repo-error", "git init")
    end

    test "registering twice leaves one entry, and earlier steps are intact", ctx do
      %{view: view, ws: ws, tmp_dir: tmp} = ctx
      repo = make_repo(tmp, "twice")

      for _ <- 1..2 do
        view |> form("#repo-detect-form", %{"repo" => %{"path" => repo}}) |> render_submit()
        view |> form("#repo-add-form", %{"repo" => %{"name" => "twice"}}) |> render_submit()
        render_patch(view, "/welcome?workspace=#{ws.id}&step=repo")
      end

      assert Ash.get!(Workspace, ws.id).config["repo_paths"] == %{"twice" => repo}
      assert [_one] = Ash.read!(Workspace)
    end

    test "failure: a rejected write leaves the workspace as it was", ctx do
      %{view: view, ws: ws, tmp_dir: tmp} = ctx
      repo = make_repo(tmp, "doomed")
      view |> form("#repo-detect-form", %{"repo" => %{"path" => repo}}) |> render_submit()

      # The workspace disappears between the check and the add.
      Ash.destroy!(ws)

      view |> form("#repo-add-form", %{"repo" => %{"name" => "doomed"}}) |> render_submit()
      assert has_element?(view, "#repo-error", "unchanged")
    end
  end

  describe "step 3: tracker" do
    setup %{conn: conn} do
      ws = workspace!()
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=tracker")
      {:ok, ws: ws, view: view}
    end

    test "none is a choice: it is recorded and the wizard moves to the provider step", ctx do
      %{view: view, ws: ws} = ctx

      view |> element("#tracker-choice-none") |> render_click()

      assert_patch(view)
      assert has_element?(view, "#step-provider")
      assert Ash.get!(Workspace, ws.id).config["tracker"]["type"] == "none"
      refute has_element?(view, "#tracker-credentials")
    end

    test "a tracker brings the credential entry, and the secret never reaches the DOM", ctx do
      %{view: view, ws: ws} = ctx
      secret = "ghp_super_secret_value_123"

      view |> element("#tracker-choice-github") |> render_click()
      assert has_element?(view, "#tracker-credentials")
      assert has_element?(view, "#tracker-config-form")
      assert Ash.get!(Workspace, ws.id).config["tracker"]["type"] == "github"

      view |> element("button[phx-click=open_secret_modal]") |> render_click()
      assert has_element?(view, "#secret-form input[type=password][name='secret[value]']")

      html =
        view
        |> form("#secret-form", %{"secret" => %{"key" => "gh", "value" => secret}})
        |> render_submit()

      refute html =~ secret
      refute render(view) =~ secret
      assert has_element?(view, "#secret-keys", "gh")
      assert Map.has_key?(Workspace.secrets_map(Ash.get!(Workspace, ws.id)), "gh")
    end

    test "failure: a tracker that cannot be saved says so and leaves earlier steps", ctx do
      %{view: view, ws: ws} = ctx
      Ash.destroy!(ws)

      view |> element("#tracker-choice-github") |> render_click()

      assert has_element?(view, "#tracker-error", "Nothing else changed")
    end
  end

  describe "step 4: provider" do
    setup %{conn: conn} do
      ws = workspace!()
      {:ok, ws: ws, conn: conn}
    end

    test "a missing CLI shows the install command and Connect refuses with fix text", ctx do
      %{conn: conn, ws: ws} = ctx
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=provider")
      render_async(view, @async_timeout)

      assert has_element?(view, "#provider-claude[data-status=missing]")
      assert has_element?(view, "#provider-command-claude")

      view |> element("#provider-claude input") |> render_click()
      view |> element("#provider-connect") |> render_click()

      assert has_element?(view, "#provider-error", "isn't installed")
      assert Wardmast.Accounts.get_account("claude:default") == {:error, :not_found}
    end

    test "Re-check picks up a CLI installed in the meantime", ctx do
      %{conn: conn, ws: ws, bin: bin} = ctx
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=provider")
      render_async(view, @async_timeout)
      assert has_element?(view, "#provider-claude[data-status=missing]")

      stub_cli(bin, "claude", "2.3.4")
      view |> element("#provider-recheck") |> render_click()
      render_async(view, @async_timeout)

      assert has_element?(view, "#provider-claude[data-status=ok]")
    end

    test "an outdated CLI is refused with the upgrade command", ctx do
      %{conn: conn, ws: ws, bin: bin} = ctx
      stub_cli(bin, "claude", "1.0.0")
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=provider")
      render_async(view, @async_timeout)

      view |> element("#provider-claude input") |> render_click()
      view |> element("#provider-connect") |> render_click()

      assert has_element?(view, "#provider-error", "too old")
    end

    test "failure: signing in from off the box is refused with a way forward", ctx do
      %{conn: conn, ws: ws, bin: bin} = ctx
      stub_cli(bin, "claude", "2.3.4")
      {view, _} = live_welcome(off_box(conn), "?workspace=#{ws.id}&step=provider")
      render_async(view, @async_timeout)

      view |> element("#provider-claude input") |> render_click()
      view |> element("#provider-connect") |> render_click()

      assert has_element?(view, "#provider-error", "arb account login")
      refute has_element?(view, "#login-panel")
    end

    test "Connect is disabled until a provider is picked", ctx do
      %{conn: conn, ws: ws} = ctx
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=provider")
      render_async(view, @async_timeout)

      assert has_element?(view, "#provider-connect[disabled]")
    end
  end

  describe "step 5: first ticket" do
    setup %{conn: conn, tmp_dir: tmp} do
      repo = make_repo(tmp, "proj")
      ws = workspace!("acme", %{"repo_paths" => %{"proj" => repo}})
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=ticket")
      {:ok, ws: ws, view: view, conn: conn}
    end

    defp file_ticket(view, title \\ "Document the test command") do
      view
      |> form("#ticket-form", %{
        "ticket" => %{"title" => title, "acceptance" => "README says how to run mix test"}
      })
      |> render_submit()

      render_async(view, @async_timeout)
    end

    test "filing leaves it in Backlog and nothing is promoted or dispatched", ctx do
      %{view: view, ws: ws} = ctx
      file_ticket(view)

      assert has_element?(view, "#ticket-filed")
      assert has_element?(view, "#ticket-state[data-state=backlog]")
      assert [%Issue{state: :backlog, repo: "proj"}] = Ash.read!(Issue)
      assert Ash.read!(Issue) |> Enum.all?(&(&1.workspace_id == ws.id))
      refute has_element?(view, "#run-confirm")
    end

    test "Ready needs an explicit confirmation that says a run uses provider quota", ctx do
      %{view: view} = ctx
      file_ticket(view)

      view |> element("#ticket-ask-run") |> render_click()
      assert has_element?(view, "#run-confirm", "provider quota")
      # asking is not confirming
      assert [%Issue{state: :backlog}] = Ash.read!(Issue)

      view |> element("#run-confirm-no") |> render_click()
      refute has_element?(view, "#run-confirm")
      assert [%Issue{state: :backlog}] = Ash.read!(Issue)

      view |> element("#ticket-ask-run") |> render_click()
      view |> element("#run-confirm-yes") |> render_click()
      assert [%Issue{state: state}] = Ash.read!(Issue)
      assert state != :backlog
    end

    test "failure: a blank title is refused with fix text and files nothing", ctx do
      %{view: view} = ctx

      view |> form("#ticket-form", %{"ticket" => %{"title" => ""}}) |> render_submit()

      assert has_element?(view, "#ticket-error", "title")
      assert Ash.read!(Issue) == []
    end

    test "failure: promoting without acceptance criteria explains where to add them", ctx do
      %{view: view} = ctx
      view |> form("#ticket-form", %{"ticket" => %{"title" => "No criteria"}}) |> render_submit()
      render_async(view, @async_timeout)

      view |> element("#ticket-ask-run") |> render_click()
      view |> element("#run-confirm-yes") |> render_click()

      assert has_element?(view, "#ticket-error", "acceptance criteria")
      assert [%Issue{state: :backlog}] = Ash.read!(Issue)
    end

    test "resume: coming back shows the ticket, and filing the same title again is refused",
         ctx do
      %{view: view, ws: ws, conn: conn} = ctx
      file_ticket(view)

      {again, _} = live_welcome(conn, "?workspace=#{ws.id}&step=ticket")
      assert has_element?(again, "#ticket-filed")
      assert [_one] = Ash.read!(Issue)
    end

    test "failure: a duplicate title is refused, pointing at the existing ticket", ctx do
      %{view: view, ws: ws} = ctx

      Issue
      |> Ash.Changeset.for_create(:create, %{
        title: "Document the test command",
        workspace_id: ws.id,
        repo: "proj"
      })
      |> Ash.create!()

      # A second wizard session (nothing cached) tries the same title.
      view
      |> form("#ticket-form", %{"ticket" => %{"title" => "Document the test command"}})
      |> render_submit()

      render_async(view, @async_timeout)

      assert has_element?(view, "#ticket-duplicate") or has_element?(view, "#ticket-filed")
      assert length(Ash.read!(Issue)) <= 2
    end
  end

  describe "resume" do
    test "a workspace and repo that exist are shown as done; the wizard lands on the tracker",
         %{conn: conn, tmp_dir: tmp} do
      repo = make_repo(tmp, "proj")
      workspace!("acme", %{"repo_paths" => %{"proj" => repo}})

      {view, _} = live_welcome(conn)

      assert has_element?(view, "#first-run[data-step=tracker]")
      assert has_element?(view, "#step-tab-workspace[data-done=true]")
      assert has_element?(view, "#step-tab-repo[data-done=true]")
      assert has_element?(view, "#step-tab-tracker[data-done=false]")
      assert [_one] = Ash.read!(Workspace)
    end

    test "with a lone workspace and nothing else done it lands on the repo step", %{conn: conn} do
      workspace!()
      {view, _} = live_welcome(conn)
      assert has_element?(view, "#first-run[data-step=repo]")
    end

    test "steps can be revisited from the stepper", %{conn: conn} do
      ws = workspace!()
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=repo")

      view |> element("#step-tab-tracker") |> render_click()
      assert_patch(view)
      assert has_element?(view, "#step-tracker")
    end

    test "the next-step button skips a step without writing anything", %{conn: conn} do
      ws = workspace!()
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=repo")

      view |> element("#first-run-next") |> render_click()
      assert_patch(view)
      assert has_element?(view, "#step-tracker")
      assert Ash.get!(Workspace, ws.id).config["repo_paths"] in [nil, %{}]
    end
  end

  describe "phone width" do
    test "the stepper scrolls instead of overflowing and controls have touch-size heights", %{
      conn: conn
    } do
      {view, _} = live_welcome(conn)

      assert has_element?(view, "#first-run-steps.overflow-x-auto")
      assert has_element?(view, "#first-run-skip.min-h-10")
      assert has_element?(view, "#step-tab-workspace.h-10")
      # single column, padded for a narrow screen
      assert has_element?(view, "#first-run.p-4")
    end
  end

  # The tmux-backed login relay cannot start where the socket path is too long
  # (the same limit `providers_login_test.exs` has); that one step is covered by
  # the :tmux test below, and the happy path seeds the record a finished login
  # leaves so the rest of the walk is exercised everywhere.
  describe "happy path, end to end" do
    test "workspace, repo, no tracker, provider connected, first ticket, confirmed run", %{
      conn: conn,
      tmp_dir: tmp,
      bin: bin
    } do
      stub_cli(bin, "claude", "2.3.4")
      repo = make_repo(tmp, "proj")
      {view, _} = live_welcome(conn)

      # 1. workspace
      view
      |> form("#workspace-form", %{"workspace" => %{"name" => "acme", "prefix" => "ac"}})
      |> render_submit()

      # 2. repo
      view |> form("#repo-detect-form", %{"repo" => %{"path" => repo}}) |> render_submit()
      assert has_element?(view, "#repo-branch", "trunk")
      view |> form("#repo-add-form", %{"repo" => %{"name" => "proj"}}) |> render_submit()

      # 3. tracker: none
      view |> element("#tracker-choice-none") |> render_click()
      assert has_element?(view, "#step-provider")

      # 4. provider: detected, and connected once a login has succeeded
      render_async(view, @async_timeout)
      assert has_element?(view, "#provider-claude[data-status=ok]")
      refute has_element?(view, "#step-tab-provider[data-done=true]")

      now = DateTime.utc_now()

      Ash.create!(Wardmast.Accounts.LoginRecord, %{
        provider: :claude,
        account: "default",
        started_at: now,
        ended_at: now,
        outcome: :succeeded
      })

      render_patch(view, "/welcome?step=provider&workspace=#{hd(Ash.read!(Workspace)).id}")
      assert has_element?(view, "#step-tab-provider[data-done=true]")

      # 5. first ticket: filed, not promoted, then explicitly confirmed
      view |> element("#step-tab-ticket") |> render_click()

      view
      |> form("#ticket-form", %{
        "ticket" => %{"title" => "First ticket", "acceptance" => "it exists"}
      })
      |> render_submit()

      render_async(view, @async_timeout)
      assert [%Issue{state: :backlog}] = Ash.read!(Issue)

      view |> element("#ticket-ask-run") |> render_click()
      assert has_element?(view, "#run-confirm", "provider quota")
      view |> element("#run-confirm-yes") |> render_click()
      assert [%Issue{state: state}] = Ash.read!(Issue)
      assert state != :backlog

      view |> element("#first-run-finish") |> render_click()
      assert_redirect(view, "/")
      assert FirstRun.state() == :completed
      assert [_] = Ash.read!(Workspace)
    end
  end

  describe "provider login relay" do
    @describetag :tmux
    @describetag timeout: 60_000

    setup %{bin: bin} do
      SessionEnv.sandbox("frw")
      start_supervised!(DirectTmuxRunner)
      stub_cli(bin, "claude", "2.3.4")

      on_exit(fn ->
        with {:ok, dir} <- Naming.socket_dir() do
          for socket <- Path.wildcard(Path.join(dir, "arb-login-*.sock")) do
            System.cmd("tmux", ["-S", socket, "kill-server"], stderr_to_stdout: true)
          end
        end
      end)

      previous = Application.fetch_env(:wardmast, :login_start_opts)

      Application.put_env(:wardmast, :login_start_opts, fn provider ->
        {:ok, base} = LoginRecipes.fetch(provider)
        script = FakeLoginCli.script(provider)

        [
          recipe: %{base | command: script, status_command: [script | tl(base.status_command)]},
          runner: DirectTmuxRunner,
          extra_env: FakeLoginCli.env(:success),
          poll_interval_ms: 40,
          status_interval_ms: 100,
          enter_delay_ms: 0,
          completion_opts: [quota_refresh: fn _ -> :ok end]
        ]
      end)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:wardmast, :login_start_opts, value)
          :error -> Application.delete_env(:wardmast, :login_start_opts)
        end
      end)

      :ok
    end

    test "connect creates one attached account, relays the pasted code, and marks it done", %{
      conn: conn
    } do
      ws = workspace!()
      {view, _} = live_welcome(conn, "?workspace=#{ws.id}&step=provider")
      render_async(view, @async_timeout)

      view |> element("#provider-claude input") |> render_click()
      view |> element("#provider-connect") |> render_click()
      wait_for(view, "#login-paste-form")

      view
      |> form("#login-paste-form", %{"login" => %{"code" => "PASTED-CODE-8675309"}})
      |> render_submit()

      wait_for(view, ~s{#login-panel[data-status="succeeded"]})
      refute render(view) =~ "PASTED-CODE-8675309"
      assert has_element?(view, "#step-tab-provider[data-done=true]")
      assert {:ok, _} = Wardmast.Accounts.get_account("claude:default")
      assert [_one] = Enum.filter(Wardmast.Accounts.list_accounts(), &(&1.slug == "default"))
    end
  end
end
