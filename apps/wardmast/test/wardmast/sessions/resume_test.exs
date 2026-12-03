defmodule Wardmast.Sessions.ResumeTest do
  @moduledoc """
  bd-avph78 (HC T12, bd-63wggf G5; RFC §7.5/§12.5): relaunching an ended
  coordinator session resumes its provider session (`claude --resume <sid>`)
  instead of starting cold, and a missing/expired provider session falls back
  to a cold start with a reason the operator can read.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Sessions
  alias Wardmast.Sessions.IdleReaper
  alias Wardmast.Sessions.Layout
  alias Wardmast.Sessions.Resume
  alias Wardmast.Sessions.Session
  alias Wardmast.Test.SessionEnv
  alias Wardmast.Test.SessionRunnerStub
  alias Wardmast.Usage.ClaudeSessionFile
  alias Wardmast.Worker.SessionArchive

  setup do
    SessionEnv.sandbox("resume")
    SessionRunnerStub.reset()

    prev_root = Application.get_env(:wardmast, :output_log_root)

    root =
      Path.join(System.tmp_dir!(), "session-resume-archive-#{System.unique_integer([:positive])}")

    Application.put_env(:wardmast, :output_log_root, root)

    on_exit(fn ->
      File.rm_rf(root)

      if prev_root,
        do: Application.put_env(:wardmast, :output_log_root, prev_root),
        else: Application.delete_env(:wardmast, :output_log_root)
    end)

    :ok
  end

  defp launch!(opts \\ []) do
    {:ok, session} =
      Sessions.launch(Keyword.merge([runner: SessionRunnerStub, ensure_reader: false], opts))

    session
  end

  defp script!(session), do: File.read!(Layout.launch_script_path(session.id))

  defp write_jsonl!(config_dir, cwd, sid, body \\ ~s({"type":"user","n":1}\n)) do
    dir = Path.join([config_dir, "projects", ClaudeSessionFile.project_slug(cwd)])
    File.mkdir_p!(dir)
    path = Path.join(dir, sid <> ".jsonl")
    File.write!(path, body)
    path
  end

  # An ended coordinator session that had a provider session on disk.
  defp ended_session!(sid, opts \\ []) do
    session = launch!(opts)
    path = write_jsonl!(session.config_dir, session.cwd, sid)
    {:ok, session} = Sessions.record_provider_session(session, sid)
    {:ok, ended} = Sessions.kill(session.id, runner: SessionRunnerStub, reason: "host reboot")
    {ended, path}
  end

  defp relaunch!(id, opts \\ []) do
    {:ok, session} =
      Sessions.relaunch(
        id,
        Keyword.merge([runner: SessionRunnerStub, ensure_reader: false], opts)
      )

    session
  end

  describe "relaunch/2 — resume" do
    test "the launch argv carries the previous provider session id" do
      sid = Ash.UUID.generate()
      {old, _path} = ended_session!(sid, name: "coord")

      new = relaunch!(old.id)

      assert new.id != old.id
      assert script!(new) =~ "--resume #{sid}"
      assert script!(new) =~ "--name"
      assert new.resumed_from_id == old.id
      assert new.resume_mode == :resumed
      assert new.resume_note =~ sid
      assert new.provider_session_id == sid
      assert new.status == :running
    end

    test "the previous transcript is seeded where the CLI looks it up" do
      sid = Ash.UUID.generate()
      {old, _path} = ended_session!(sid)

      new = relaunch!(old.id)

      assert {:ok, path} = ClaudeSessionFile.locate(new.config_dir, sid)
      assert path =~ ClaudeSessionFile.project_slug(new.cwd)
      assert File.read!(path) =~ ~s("n":1)
    end

    test "carries the row's launch shape over" do
      sid = Ash.UUID.generate()
      {old, _} = ended_session!(sid, name: "keeper", can_dispatch: true)

      new = relaunch!(old.id)

      assert new.name == "keeper"
      assert new.can_dispatch == true
      assert new.kind == :coordinator
      assert new.provider == :claude_code
    end

    test "falls back to the archived copy when the config dir no longer holds the file" do
      sid = Ash.UUID.generate()
      {old, path} = ended_session!(sid)
      assert SessionArchive.archived?(old.id)
      File.rm!(path)

      new = relaunch!(old.id)

      assert new.resume_mode == :resumed
      assert script!(new) =~ "--resume #{sid}"
      assert {:ok, seeded} = ClaudeSessionFile.locate(new.config_dir, sid)
      assert File.read!(seeded) =~ ~s("n":1)
    end
  end

  describe "relaunch/2 — cold-start fallback" do
    test "a provider session that is gone starts cold, with the reason on the row" do
      sid = Ash.UUID.generate()
      {old, path} = ended_session!(sid)
      File.rm!(path)
      File.rm!(SessionArchive.path_for(old.id))

      new = relaunch!(old.id)

      refute script!(new) =~ "--resume"
      assert new.resume_mode == :cold
      assert new.resume_note =~ sid
      assert new.resume_note =~ "expired"
      assert new.resumed_from_id == old.id
      assert new.provider_session_id == nil
      assert new.status == :running
    end

    test "a row that never recorded a provider session starts cold with that reason" do
      old = launch!()
      {:ok, old} = Sessions.kill(old.id, runner: SessionRunnerStub)

      new = relaunch!(old.id)

      refute script!(new) =~ "--resume"
      assert new.resume_mode == :cold
      assert new.resume_note =~ "never recorded"
    end

    test "a provider with no resumable session starts cold" do
      old = launch!(provider: :agy)
      {:ok, old} = Sessions.record_provider_session(old, Ash.UUID.generate())
      {:ok, old} = Sessions.kill(old.id, runner: SessionRunnerStub)

      assert {:cold, reason} = Resume.plan(old)
      assert reason =~ "agy"
    end

    test "a transcript that cannot be seeded degrades to cold rather than failing the launch" do
      sid = Ash.UUID.generate()
      {old, path} = ended_session!(sid)
      File.rm!(path)
      # an unreadable archive: present but not gzip
      archive = SessionArchive.path_for(old.id)
      File.mkdir_p!(Path.dirname(archive))
      File.write!(archive, "not gzip")

      new = relaunch!(old.id)

      refute script!(new) =~ "--resume"
      assert new.resume_mode == :cold
      assert new.resume_note =~ "Could not seed"
    end
  end

  describe "relaunch/2 — guards" do
    test "a running session is not relaunched" do
      session = launch!()
      assert {:error, :still_running} = Sessions.relaunch(session.id, runner: SessionRunnerStub)
    end

    test "an unknown id is not_found" do
      assert {:error, :not_found} = Sessions.relaunch(Ash.UUID.generate(), [])
    end

    test "a session already relaunched is not relaunched twice while its child lives" do
      sid = Ash.UUID.generate()
      {old, _} = ended_session!(sid)
      child = relaunch!(old.id)

      assert {:error, {:already_relaunched, child_id}} =
               Sessions.relaunch(old.id, runner: SessionRunnerStub, ensure_reader: false)

      assert child_id == child.id
    end

    test "only coordinator sessions are relaunchable" do
      login = launch!(kind: :login, login_account: "acct")
      {:ok, login} = Sessions.kill(login.id, runner: SessionRunnerStub)

      assert {:error, :not_relaunchable} =
               Sessions.relaunch(login.id, runner: SessionRunnerStub)
    end
  end

  describe "lineage: idle reaper and compaction rollover" do
    test "an idle-reaped session resumes the provider id it had rolled onto" do
      first = Ash.UUID.generate()
      rolled = Ash.UUID.generate()

      # compaction rolled the live row onto a new id before it went idle
      old = launch!()
      write_jsonl!(old.config_dir, old.cwd, first)
      write_jsonl!(old.config_dir, old.cwd, rolled, ~s({"type":"user","n":2}\n))
      {:ok, old} = Sessions.record_provider_session(old, first)
      {:ok, old} = Sessions.record_provider_session(old, rolled)

      assert :ok =
               IdleReaper.reap(
                 idle_ttl_ms: 1_000,
                 now: DateTime.add(DateTime.utc_now(), 48, :hour),
                 runner: SessionRunnerStub
               )

      assert {:ok, %Session{status: :ended}} = Sessions.get(old.id)

      new = relaunch!(old.id)

      assert script!(new) =~ "--resume #{rolled}"
      refute script!(new) =~ "--resume #{first}"
    end

    test "a relaunched row that rolls over is itself relaunchable from the new id" do
      sid = Ash.UUID.generate()
      {old, _} = ended_session!(sid)
      child = relaunch!(old.id)

      later = Ash.UUID.generate()
      write_jsonl!(child.config_dir, child.cwd, later, ~s({"type":"user","n":3}\n))
      {:ok, child} = Sessions.record_provider_session(child, later)
      {:ok, child} = Sessions.kill(child.id, runner: SessionRunnerStub)

      grandchild = relaunch!(child.id)

      assert script!(grandchild) =~ "--resume #{later}"
      assert grandchild.resumed_from_id == child.id
      assert Resume.lineage(grandchild) |> Enum.map(& &1.id) == [grandchild.id, child.id, old.id]
    end
  end

  describe "plan/1" do
    test "an ended row with its transcript on disk plans a resume" do
      sid = Ash.UUID.generate()
      {old, path} = ended_session!(sid)

      assert {:resume, %{provider_session_id: ^sid, source: {:file, ^path}}} = Resume.plan(old)
    end

    test "offers resume for an ended row only" do
      sid = Ash.UUID.generate()
      {old, _} = ended_session!(sid)
      live = launch!()

      assert Resume.offer?(old)
      refute Resume.offer?(live)
    end
  end
end
