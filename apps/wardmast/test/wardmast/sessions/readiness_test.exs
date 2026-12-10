defmodule Wardmast.Sessions.ReadinessTest do
  @moduledoc """
  The first-run readiness preflight (bd-c18nyt): tmux, a provider CLI, a
  connected account, a workspace and login-independent start — each with a
  pass/warn/fail status and, when it is not a pass, the fix.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Accounts.ProviderAccount
  alias Wardmast.Sessions.Readiness
  alias Wardmast.Tasks.Workspace

  defp account!(provider, slug),
    do: Ash.create!(ProviderAccount, %{provider: provider, slug: slug})

  defp workspace!(name), do: Ash.create!(Workspace, %{name: name, prefix: "rd"})

  defp found(_name), do: "/usr/bin/true"

  # Everything present unless a test says otherwise.
  defp opts(extra \\ []) do
    Keyword.merge(
      [
        find_executable: &found/1,
        os: {:unix, :linux},
        service_installed?: fn -> true end,
        linger: fn -> :enabled end
      ],
      extra
    )
  end

  defp item(report, id), do: Enum.find(report.items, &(&1.id == id))

  defp ready_host! do
    account!(:claude, "rd-claude")
    account!(:antigravity, "rd-agy")
    workspace!("rd-ws")
  end

  describe "report/1" do
    test "every item passes on a fully set up host" do
      ready_host!()
      report = Readiness.report(opts())

      assert Enum.map(report.items, & &1.id) ==
               [:tmux, :provider_cli, :account, :workspace, :boot_start]

      assert Enum.all?(report.items, &(&1.status == :pass))
      assert Enum.all?(report.items, &(&1.fix == nil))
      assert report.ready?
      assert report.hidden_providers == []
    end

    test "tmux missing fails with the install fix" do
      ready_host!()
      report = Readiness.report(opts(find_executable: fn n -> if n != "tmux", do: "/x/" <> n end))

      assert %{status: :fail, fix: fix} = item(report, :tmux)
      assert fix =~ "Install tmux"
      refute report.ready?
    end

    test "no provider CLI fails; one CLI is enough to pass" do
      ready_host!()
      none = Readiness.report(opts(find_executable: fn n -> if n == "tmux", do: "/x/tmux" end))
      assert %{status: :fail, fix: fix} = item(none, :provider_cli)
      assert fix =~ "PATH"

      only_claude =
        Readiness.report(opts(find_executable: fn n -> if n != "agy", do: "/x/" <> n end))

      assert %{status: :pass} = item(only_claude, :provider_cli)
    end

    test "no connected account fails with a pointer to /providers" do
      workspace!("rd-ws")
      report = Readiness.report(opts())

      assert %{status: :fail, fix: fix} = item(report, :account)
      assert fix =~ "/providers"
      refute report.ready?
    end

    test "a parked account does not count as connected" do
      workspace!("rd-ws")
      Ash.create!(ProviderAccount, %{provider: :claude, slug: "rd-parked", enabled: false})

      assert %{status: :fail} = item(Readiness.report(opts()), :account)
    end

    test "no workspace fails with a pointer to /welcome" do
      account!(:claude, "rd-claude")
      report = Readiness.report(opts())

      assert %{status: :fail, fix: fix} = item(report, :workspace)
      assert fix =~ "/welcome"
    end

    test "providers hidden from the launch form are explained" do
      account!(:claude, "rd-claude")
      workspace!("rd-ws")
      report = Readiness.report(opts())

      assert [%{provider: "agy", causes: [:no_account], reason: reason}] =
               report.hidden_providers

      assert reason =~ "no connected account"
    end
  end

  describe "report/1 — login-independent start" do
    setup do
      ready_host!()
      :ok
    end

    test "linux, service installed, linger on: pass" do
      assert %{status: :pass} = item(Readiness.report(opts()), :boot_start)
    end

    test "linux, service installed, linger off: warn with the enable-linger fix" do
      report = Readiness.report(opts(linger: fn -> :disabled end))

      assert %{status: :warn, fix: fix} = item(report, :boot_start)
      assert fix =~ "loginctl enable-linger"
      assert report.ready?, "boot start is advisory and must not block readiness"
    end

    test "linux, linger cannot be read: warn, not a false pass" do
      assert %{status: :warn} =
               item(Readiness.report(opts(linger: fn -> :unknown end)), :boot_start)
    end

    test "linux, no service installed: warn pointing at arb install service" do
      report = Readiness.report(opts(service_installed?: fn -> false end))

      assert %{status: :warn, fix: fix} = item(report, :boot_start)
      assert fix =~ "arb install service"
    end

    test "macOS, LaunchAgent installed: pass" do
      report = Readiness.report(opts(os: {:unix, :darwin}))
      assert %{status: :pass, detail: detail} = item(report, :boot_start)
      assert detail =~ "LaunchAgent"
    end

    test "macOS, no LaunchAgent: warn" do
      report = Readiness.report(opts(os: {:unix, :darwin}, service_installed?: fn -> false end))
      assert %{status: :warn, fix: fix} = item(report, :boot_start)
      assert fix =~ "arb install service"
    end
  end
end
