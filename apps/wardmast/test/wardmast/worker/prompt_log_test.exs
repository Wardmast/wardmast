defmodule Wardmast.Worker.PromptLogTest do
  # async: false — we swap the :output_log_root application env per test.
  use ExUnit.Case, async: false

  alias Wardmast.Worker.PromptLog

  setup do
    prev = Application.get_env(:wardmast, :output_log_root)
    root = Path.join(System.tmp_dir!(), "prompt-log-test-#{System.unique_integer([:positive])}")
    Application.put_env(:wardmast, :output_log_root, root)

    on_exit(fn ->
      File.rm_rf(root)

      if prev do
        Application.put_env(:wardmast, :output_log_root, prev)
      else
        Application.delete_env(:wardmast, :output_log_root)
      end
    end)

    %{root: root, run_id: "run-#{System.unique_integer([:positive])}"}
  end

  test "path_for/1 lives beside the transcript, keyed by run id", %{root: root, run_id: run_id} do
    assert PromptLog.path_for(run_id) == Path.join(root, run_id <> ".prompt")
  end

  test "write/2 creates the parent dir and persists the prompt verbatim", %{
    root: root,
    run_id: run_id
  } do
    refute File.dir?(root)

    assert :ok = PromptLog.write(run_id, "you are a helpful worker\n\ndo the thing")
    assert File.dir?(root)
    assert {:ok, "you are a helpful worker\n\ndo the thing"} = PromptLog.read(run_id)
  end

  test "write/2 overwrites rather than appends on a re-open (one prompt per run)", %{
    run_id: run_id
  } do
    :ok = PromptLog.write(run_id, "first")
    :ok = PromptLog.write(run_id, "second")

    assert {:ok, "second"} = PromptLog.read(run_id)
  end

  test "read/1 returns {:error, :enoent} when no prompt file exists", %{run_id: run_id} do
    assert {:error, :enoent} = PromptLog.read(run_id)
  end

  test "write/2 rejects a blank/invalid run id" do
    assert {:error, :invalid_run_id} = PromptLog.write("", "prompt")
    assert {:error, :invalid_run_id} = PromptLog.write(nil, "prompt")
  end

  test "sha256/1 is a stable hex digest of the exact content" do
    digest = PromptLog.sha256("hello world")
    assert digest == PromptLog.sha256("hello world")
    assert digest != PromptLog.sha256("hello world!")
    assert String.length(digest) == 64
    assert digest =~ ~r/^[0-9a-f]{64}$/
  end

  test "append/2 adds a separated continuation to an existing prompt file", %{run_id: run_id} do
    :ok = PromptLog.write(run_id, "original prompt")
    :ok = PromptLog.append(run_id, "nudge: please commit")

    assert {:ok, content} = PromptLog.read(run_id)
    assert content =~ "original prompt"
    assert content =~ "nudge: please commit"
    assert content =~ ~r/original prompt.*nudge: please commit/s
  end

  test "a reader racing an overwrite never sees an empty or partial prompt", %{run_id: run_id} do
    # `File.write/2` truncates before it writes, so a concurrent reader (a test
    # asserting on the prompt, `arb worker prompt`) could observe "" or a prefix.
    # The write must be atomic: every read is either the old or the new prompt.
    old = String.duplicate("old prompt line\n", 20_000)
    new = String.duplicate("new prompt line\n", 20_000)
    :ok = PromptLog.write(run_id, old)

    writer =
      Task.async(fn ->
        for i <- 1..200 do
          :ok = PromptLog.write(run_id, if(rem(i, 2) == 0, do: old, else: new))
        end
      end)

    # Sample reads while the writer is overwriting.
    bad =
      Enum.reduce_while(1..2_000, [], fn _, acc ->
        case PromptLog.read(run_id) do
          {:ok, c} when c == old or c == new -> {:cont, acc}
          other -> {:halt, [other | acc]}
        end
      end)

    Task.await(writer, 30_000)

    assert bad == [],
           "a read observed a torn prompt: #{inspect(bad, limit: 3, printable_limit: 40)}"
  end
end
