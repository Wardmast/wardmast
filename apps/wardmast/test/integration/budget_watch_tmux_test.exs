defmodule Wardmast.Integration.BudgetWatchTmuxTest do
  @moduledoc """
  bd-cq6kua (HC T10): the soft-budget stop note against a **real tmux
  server**.

  `Wardmast.Sessions.BudgetWatchTest` proves the policy against
  `Wardmast.Test.ScriptedPty`, which records what is typed. It cannot prove
  what a pane does with it: that the note typed through
  `Wardmast.Sessions.Terminal.Tmux` (`send-keys -H`) arrives as the text it
  is, and that the Enter written after it submits it as a line. A scripted
  pane would pass a note that lands as key names, or one that is never
  submitted.

  The pane runs `cat` in a cooked tty: the line discipline echoes what is
  typed and hands `cat` the line only when the CR arrives, so the note
  appearing **twice** — the echo, then `cat`'s copy — is the proof that it was
  submitted, not just typed.

  Same discipline as `Wardmast.Integration.SessionTmuxTest`: an exact socket
  in a short private scratch dir (a unix socket path is capped near 108
  bytes), torn down with `kill-server` on that socket — never a pattern.
  Runs wherever tmux is installed (`test_helper.exs` excludes `:tmux`
  otherwise).
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Repo
  alias Wardmast.Sessions
  alias Wardmast.Sessions.BudgetWatch
  alias Wardmast.Sessions.Terminal.Tmux
  alias Wardmast.Test.SessionEnv
  alias Wardmast.Test.SessionRunnerStub

  @moduletag :tmux
  @moduletag timeout: 60_000

  @marker "[Wardmast] Soft budget reached"

  setup do
    SessionEnv.sandbox("budget-watch-tmux")
    SessionRunnerStub.reset()

    dir =
      Path.join(
        System.tmp_dir!(),
        "arb-bw-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    socket = Path.join(dir, "s.sock")

    # Wide enough that the note never wraps, so a captured line is a whole
    # line of the pane.
    {_out, 0} =
      System.cmd(
        "tmux",
        ["-S", socket, "new-session", "-d", "-s", "coord", "-x", "400", "-y", "20", "cat"],
        stderr_to_stdout: true
      )

    on_exit(fn ->
      _ = System.cmd("tmux", ["-S", socket, "kill-server"], stderr_to_stdout: true)
      File.rm_rf(dir)
    end)

    # A real coordinator row (the stub runner stands in for systemd-run),
    # pointed at this test's tmux server: no action writes `tmux_socket`
    # after launch, and the sandbox's own socket path can exceed the cap.
    {:ok, session} = Sessions.launch(runner: SessionRunnerStub, ensure_reader: false)

    %{num_rows: 1} =
      Repo.query!("UPDATE sessions SET tmux_socket = ?1 WHERE id = ?2", [socket, session.id])

    %{session: session, socket: socket}
  end

  defp pane_lines(socket) do
    {out, 0} =
      System.cmd("tmux", ["-S", socket, "capture-pane", "-p", "-t", "coord"],
        stderr_to_stdout: true
      )

    String.split(out, "\n")
  end

  # Poll the pane until `fun` accepts its lines; a deadline, not a sleep.
  defp await_pane(socket, fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 10_000
    lines = pane_lines(socket)

    cond do
      fun.(lines) ->
        lines

      System.monotonic_time(:millisecond) > deadline ->
        flunk("timed out waiting for the pane; it shows:\n" <> Enum.join(lines, "\n"))

      true ->
        receive do
        after
          50 -> await_pane(socket, fun, deadline)
        end
    end
  end

  defp note_lines(lines), do: Enum.filter(lines, &String.contains?(&1, @marker))

  test "the stop note lands in the real pane as text, and its Enter submits it", %{
    session: session,
    socket: socket
  } do
    watch =
      start_supervised!(
        {BudgetWatch,
         name: nil,
         enabled?: false,
         soft_budget: [daily_budget_usd: 20.0],
         terminal: Tmux,
         submit_delay_ms: 200}
      )

    assert BudgetWatch.observe(watch, session.id, 20.5) == :noted

    lines = await_pane(socket, &(length(note_lines(&1)) >= 2))

    # The echo of what was typed, then `cat`'s copy of the submitted line:
    # identical, and each the whole note on one line.
    assert [typed, submitted] = note_lines(lines)
    assert typed == submitted
    assert typed =~ "has spent $20.50 today against its daily share of $20.00"
    assert typed =~ "then stop and wait for the operator."

    {:ok, noted} = Sessions.get(session.id)
    assert %DateTime{} = noted.budget_noted_at
  end
end
