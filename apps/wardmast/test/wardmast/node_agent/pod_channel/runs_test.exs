defmodule Wardmast.NodeAgent.PodChannel.RunsTest do
  @moduledoc """
  The controller's table of the runs it assigned (`docs/design/remote-workers.md`
  §16 K§9.3): who may use the pod channel, as which bridge, from where, and
  until when. A leaf certificate chains to the CA for *any* run the CA ever
  signed for; this table is what makes it "a live run this controller assigned".
  """
  use ExUnit.Case, async: true

  alias Wardmast.NodeAgent.PodChannel.{Cert, Runs}
  alias Wardmast.NodeAgent.RunSpec

  @pod_ip {10, 42, 0, 61}

  defp spec!(run \\ "run-1", bridges \\ ["proxy", "arb"]) do
    {:ok, spec} =
      RunSpec.validate(%{
        "version" => 1,
        "run" => run,
        "task" => "bd-abc",
        "name" => "arb-#{run}",
        "image" => %{
          "tag" => "localhost/arbiter-dev/beam:abc123",
          "ref" => "reg.example/r/worker@sha256:" <> String.duplicate("a", 64)
        },
        "cwd" => "/work/tree",
        "mounts" => [%{"kind" => "worktree", "path" => "/work/tree"}],
        "bridges" => Enum.map(bridges, &%{"name" => &1, "path" => "/var/eg/#{&1}.sock"}),
        "secrets" => %{"TOKEN" => "s3cret"},
        "command" => ["claude"]
      })

    spec
  end

  setup do
    now = DateTime.utc_now()
    ca = Cert.ca(DateTime.add(now, -60), DateTime.add(now, 3600))
    server = start_supervised!({Runs, ca: ca, name: nil})
    %{server: server, ca: ca, deadline: DateTime.add(now, 600)}
  end

  # The leaf the pod would hold, read back out of the `/boot` tar.
  defp boot!(server, nonce) do
    {:ok, run, tar} = Runs.redeem(server, nonce, @pod_ip)
    {:ok, files} = :erl_tar.extract({:binary, tar}, [:memory])
    files = Map.new(files, fn {n, b} -> {to_string(n), b} end)
    {run, files}
  end

  defp der(files, ou) do
    [{:Certificate, der, _}] = :public_key.pem_decode(files["tls/#{ou}.crt"])
    der
  end

  describe "register/3" do
    test "returns a boot nonce and mints a leaf per bridge plus the control leaf", ctx do
      assert {:ok, nonce} = Runs.register(ctx.server, spec!(), ctx.deadline)
      :ok = Runs.bind_pod_ip(ctx.server, "run-1", @pod_ip)

      {"run-1", files} = boot!(ctx.server, nonce)

      for ou <- ~w(proxy arb control) do
        assert %{cn: "run-1", ou: ^ou} = Cert.subject(der(files, ou))
        assert {:ok, _} = :public_key.pkix_path_validation(ctx.ca.der, [der(files, ou)], [])
      end
    end

    test "a leaf lasts until the run's deadline", ctx do
      {:ok, nonce} = Runs.register(ctx.server, spec!(), ctx.deadline)
      :ok = Runs.bind_pod_ip(ctx.server, "run-1", @pod_ip)
      {_, files} = boot!(ctx.server, nonce)

      otp = :public_key.pkix_decode_cert(der(files, "proxy"), :otp)
      {:Validity, _, {:utcTime, not_after}} = elem(elem(otp, 1), 5)
      assert to_string(not_after) == Calendar.strftime(ctx.deadline, "%y%m%d%H%M%SZ")
    end

    test "refuses a deadline that has passed", ctx do
      past = DateTime.add(DateTime.utc_now(), -5)
      assert {:error, :deadline_passed} = Runs.register(ctx.server, spec!(), past)
    end

    test "refuses to register a live run twice", ctx do
      {:ok, _} = Runs.register(ctx.server, spec!(), ctx.deadline)
      assert {:error, :already_registered} = Runs.register(ctx.server, spec!(), ctx.deadline)
    end

    test "refuses a spec that names the reserved control bridge", ctx do
      assert {:error, :reserved_bridge_name} =
               Runs.register(ctx.server, spec!("run-1", ["proxy", "control"]), ctx.deadline)
    end
  end

  describe "redeem/3" do
    test "delivers the secrets once, to the pod's IP", ctx do
      {:ok, nonce} = Runs.register(ctx.server, spec!(), ctx.deadline)
      :ok = Runs.bind_pod_ip(ctx.server, "run-1", @pod_ip)

      {"run-1", files} = boot!(ctx.server, nonce)
      assert files["secrets.env"] =~ "s3cret"

      assert {:error, :unknown} = Runs.redeem(ctx.server, nonce, @pod_ip)
    end

    test "refuses another address and spends the nonce", ctx do
      {:ok, nonce} = Runs.register(ctx.server, spec!(), ctx.deadline)
      :ok = Runs.bind_pod_ip(ctx.server, "run-1", @pod_ip)

      assert {:error, :wrong_ip} = Runs.redeem(ctx.server, nonce, {10, 42, 0, 99})
      assert {:error, :unknown} = Runs.redeem(ctx.server, nonce, @pod_ip)
    end

    test "is not possible before the pod's IP is known", ctx do
      {:ok, nonce} = Runs.register(ctx.server, spec!(), ctx.deadline)
      assert {:error, :unbound} = Runs.redeem(ctx.server, nonce, @pod_ip)
    end

    test "expires with the boot window", ctx do
      server = start_supervised!({Runs, ca: ctx.ca, name: nil, boot_ttl_ms: 0}, id: :short)
      {:ok, nonce} = Runs.register(server, spec!(), ctx.deadline)
      :ok = Runs.bind_pod_ip(server, "run-1", @pod_ip)

      assert {:error, :expired} = Runs.redeem(server, nonce, @pod_ip)
    end
  end

  describe "authorize/4" do
    setup ctx do
      {:ok, nonce} = Runs.register(ctx.server, spec!(), ctx.deadline)
      :ok = Runs.bind_pod_ip(ctx.server, "run-1", @pod_ip)
      {"run-1", files} = boot!(ctx.server, nonce)
      %{files: files}
    end

    test "a minted bridge leaf, from the pod, is let in as that bridge", ctx do
      assert {:ok, %{run: "run-1", name: "proxy"}} =
               Runs.authorize(ctx.server, :bridge, der(ctx.files, "proxy"), @pod_ip)

      assert {:ok, %{run: "run-1", name: "arb"}} =
               Runs.authorize(ctx.server, :bridge, der(ctx.files, "arb"), @pod_ip)
    end

    test "the control leaf is not a bridge, and a bridge leaf is not control", ctx do
      assert {:error, :wrong_purpose} =
               Runs.authorize(ctx.server, :bridge, der(ctx.files, "control"), @pod_ip)

      assert {:error, :wrong_purpose} =
               Runs.authorize(ctx.server, :control, der(ctx.files, "proxy"), @pod_ip)

      assert {:ok, %{run: "run-1"}} =
               Runs.authorize(ctx.server, :control, der(ctx.files, "control"), @pod_ip)
    end

    test "refuses a CA-signed leaf for a run this controller never assigned", ctx do
      now = DateTime.utc_now()

      stray =
        Cert.leaf(ctx.ca, "run-other", "proxy", DateTime.add(now, -60), DateTime.add(now, 60))

      assert {:error, :unknown_run} = Runs.authorize(ctx.server, :bridge, stray.der, @pod_ip)
    end

    test "refuses a CA-signed leaf for a bridge the run's spec never named", ctx do
      now = DateTime.utc_now()
      stray = Cert.leaf(ctx.ca, "run-1", "git", DateTime.add(now, -60), DateTime.add(now, 60))

      assert {:error, :unknown_bridge} = Runs.authorize(ctx.server, :bridge, stray.der, @pod_ip)
    end

    test "refuses a CA-signed leaf for a named bridge that is not the one it minted", ctx do
      now = DateTime.utc_now()
      forged = Cert.leaf(ctx.ca, "run-1", "proxy", DateTime.add(now, -60), DateTime.add(now, 60))

      assert {:error, :leaf_mismatch} = Runs.authorize(ctx.server, :bridge, forged.der, @pod_ip)
    end

    test "refuses the right leaf from another address", ctx do
      assert {:error, :wrong_ip} =
               Runs.authorize(ctx.server, :bridge, der(ctx.files, "proxy"), {10, 42, 0, 99})
    end

    test "refuses everything once the run is released", ctx do
      :ok = Runs.release(ctx.server, "run-1")

      assert {:error, :unknown_run} =
               Runs.authorize(ctx.server, :bridge, der(ctx.files, "proxy"), @pod_ip)

      assert {:error, :unknown_run} =
               Runs.authorize(ctx.server, :control, der(ctx.files, "control"), @pod_ip)
    end

    test "refuses a certificate that is not a certificate", ctx do
      assert {:error, :bad_certificate} = Runs.authorize(ctx.server, :bridge, "garbage", @pod_ip)
    end
  end

  # K15: after a controller restart the table is empty, but the pod holds its leaves. The
  # pod carries a record of the public facts (bridge names, leaf fingerprints, deadline), and
  # `adopt/3` rebuilds the entry from it: nothing secret, and the same strictness.
  describe "channel_record/2 and adopt/3 (a controller restart)" do
    setup ctx do
      {:ok, nonce} = Runs.register(ctx.server, spec!(), ctx.deadline)
      :ok = Runs.bind_pod_ip(ctx.server, "run-1", @pod_ip)
      {"run-1", files} = boot!(ctx.server, nonce)
      {:ok, record} = Runs.channel_record(ctx.server, "run-1")

      # the restart: a new, empty table over the same CA
      fresh = start_supervised!({Runs, ca: ctx.ca, name: nil}, id: :fresh)
      %{files: files, record: record, fresh: fresh}
    end

    test "the record is public JSON: names, fingerprints and a deadline, no key", ctx do
      assert ctx.record["bridges"] == ["proxy", "arb"]
      assert Map.keys(ctx.record["leaves"]) |> Enum.sort() == ~w(arb control proxy)
      assert ctx.record["deadline"] == DateTime.to_iso8601(ctx.deadline)
      assert {:ok, _} = Jason.encode(ctx.record)
      refute Jason.encode!(ctx.record) =~ "PRIVATE"
    end

    test "an adopted run's leaves, from its pod, are let in exactly as before", ctx do
      assert {:ok, :adopted} = Runs.adopt(ctx.fresh, "run-1", ctx.record)
      :ok = Runs.bind_pod_ip(ctx.fresh, "run-1", @pod_ip)

      assert {:ok, %{run: "run-1", name: "proxy"}} =
               Runs.authorize(ctx.fresh, :bridge, der(ctx.files, "proxy"), @pod_ip)

      assert {:ok, %{run: "run-1", name: "arb"}} =
               Runs.authorize(ctx.fresh, :bridge, der(ctx.files, "arb"), @pod_ip)

      assert {:ok, %{run: "run-1"}} =
               Runs.authorize(ctx.fresh, :control, der(ctx.files, "control"), @pod_ip)

      assert {:error, :wrong_purpose} =
               Runs.authorize(ctx.fresh, :bridge, der(ctx.files, "control"), @pod_ip)

      assert {:error, :wrong_ip} =
               Runs.authorize(ctx.fresh, :bridge, der(ctx.files, "proxy"), {10, 42, 0, 99})
    end

    test "a CA-signed leaf the original table did not mint is still refused", ctx do
      {:ok, :adopted} = Runs.adopt(ctx.fresh, "run-1", ctx.record)
      :ok = Runs.bind_pod_ip(ctx.fresh, "run-1", @pod_ip)
      now = DateTime.utc_now()
      forged = Cert.leaf(ctx.ca, "run-1", "proxy", DateTime.add(now, -60), DateTime.add(now, 60))

      assert {:error, :leaf_mismatch} = Runs.authorize(ctx.fresh, :bridge, forged.der, @pod_ip)

      other = Cert.leaf(ctx.ca, "run-1", "git", DateTime.add(now, -60), DateTime.add(now, 60))
      assert {:error, :unknown_bridge} = Runs.authorize(ctx.fresh, :bridge, other.der, @pod_ip)
    end

    test "an adopted run has no boot nonce, takes commands and can be released", ctx do
      {:ok, :adopted} = Runs.adopt(ctx.fresh, "run-1", ctx.record)
      :ok = Runs.bind_pod_ip(ctx.fresh, "run-1", @pod_ip)

      assert {:error, _} = Runs.redeem(ctx.fresh, "anything", @pod_ip)
      :ok = Runs.push_command(ctx.fresh, "run-1", %{"op" => "checkpoint"})
      assert {:ok, [%{"op" => "checkpoint"}]} = Runs.await_commands(ctx.fresh, "run-1", 10)

      :ok = Runs.release(ctx.fresh, "run-1")

      assert {:error, :unknown_run} =
               Runs.authorize(ctx.fresh, :bridge, der(ctx.files, "proxy"), @pod_ip)
    end

    test "adopting a run the table already has changes nothing", ctx do
      assert {:ok, :present} = Runs.adopt(ctx.server, "run-1", ctx.record)

      assert {:ok, %{run: "run-1"}} =
               Runs.authorize(ctx.server, :bridge, der(ctx.files, "proxy"), @pod_ip)
    end

    test "the adopted run is dropped at its deadline like a registered one", ctx do
      soon = DateTime.add(DateTime.utc_now(), 1)
      {:ok, _} = Runs.register(ctx.server, spec!("run-2"), soon)
      {:ok, record} = Runs.channel_record(ctx.server, "run-2")
      {:ok, :adopted} = Runs.adopt(ctx.fresh, "run-2", record)
      assert_eventually(fn -> "run-2" not in Runs.live_runs(ctx.fresh) end)
    end

    test "a damaged, expired or reserved-name record is refused", ctx do
      assert {:error, :bad_record} = Runs.adopt(ctx.fresh, "run-1", %{})
      assert {:error, :bad_record} = Runs.adopt(ctx.fresh, "run-1", "nope")

      assert {:error, :bad_record} =
               Runs.adopt(ctx.fresh, "run-1", put_in(ctx.record["leaves"]["proxy"], "xyz"))

      assert {:error, :bad_record} =
               Runs.adopt(
                 ctx.fresh,
                 "run-1",
                 Map.delete(ctx.record["leaves"], "control") &&
                   %{ctx.record | "leaves" => Map.delete(ctx.record["leaves"], "control")}
               )

      past = DateTime.add(DateTime.utc_now(), -5) |> DateTime.to_iso8601()

      assert {:error, :deadline_passed} =
               Runs.adopt(ctx.fresh, "run-1", %{ctx.record | "deadline" => past})

      reserved = %{ctx.record | "bridges" => ["control"]}
      assert {:error, :bad_record} = Runs.adopt(ctx.fresh, "run-1", reserved)
      assert Runs.live_runs(ctx.fresh) == []
    end

    test "the record of an unknown run is an error", ctx do
      assert {:error, :unknown_run} = Runs.channel_record(ctx.server, "run-nope")
    end
  end

  # SI10: which login (if any) a run's pod may carry back over `PUT :9444/credential`. The
  # table answers from what it was given at `register/3` (the run's spec) or `adopt/3` (the
  # pod's record), never from the pod's request.
  describe "credential/2 (SI10)" do
    alias Wardmast.Test.K8sPodFixtures, as: Fx

    test "a run whose spec delivers a Codex login carries back \"codex\"", ctx do
      {:ok, _} = Runs.register(ctx.server, Fx.codex_spec(%{"run" => "run-1"}), ctx.deadline)
      assert Runs.credential(ctx.server, "run-1") == {:ok, "codex"}
    end

    test "a run without a delivered login has none to carry back", ctx do
      {:ok, _} = Runs.register(ctx.server, spec!(), ctx.deadline)
      assert Runs.credential(ctx.server, "run-1") == {:error, :no_login}
    end

    test "a run the table does not hold, or no longer holds, has none", ctx do
      assert Runs.credential(ctx.server, "run-nope") == {:error, :unknown_run}

      {:ok, _} = Runs.register(ctx.server, Fx.codex_spec(%{"run" => "run-1"}), ctx.deadline)
      :ok = Runs.release(ctx.server, "run-1")
      assert Runs.credential(ctx.server, "run-1") == {:error, :unknown_run}
    end

    test "the record carries the provider's name across a restart, and nothing of the login",
         ctx do
      {:ok, _} = Runs.register(ctx.server, Fx.codex_spec(%{"run" => "run-1"}), ctx.deadline)
      {:ok, record} = Runs.channel_record(ctx.server, "run-1")

      assert record["credential"] == "codex"
      refute Jason.encode!(record) =~ "RT-SI10-POD-LOGIN"
      refute Jason.encode!(record) =~ Base.encode64(Fx.codex_login())

      fresh = start_supervised!({Runs, ca: ctx.ca, name: nil}, id: :fresh)
      assert {:ok, :adopted} = Runs.adopt(fresh, "run-1", record)
      assert Runs.credential(fresh, "run-1") == {:ok, "codex"}
    end

    test "a run without a login writes the record it always did, and adopts without one", ctx do
      {:ok, _} = Runs.register(ctx.server, spec!(), ctx.deadline)
      {:ok, record} = Runs.channel_record(ctx.server, "run-1")

      assert Map.keys(record) |> Enum.sort() == ~w(bridges deadline leaves)

      fresh = start_supervised!({Runs, ca: ctx.ca, name: nil}, id: :fresh)
      assert {:ok, :adopted} = Runs.adopt(fresh, "run-1", record)
      assert Runs.credential(fresh, "run-1") == {:error, :no_login}
    end

    test "a record naming a provider the agent does not carry back is refused", ctx do
      {:ok, _} = Runs.register(ctx.server, Fx.codex_spec(%{"run" => "run-1"}), ctx.deadline)
      {:ok, record} = Runs.channel_record(ctx.server, "run-1")
      fresh = start_supervised!({Runs, ca: ctx.ca, name: nil}, id: :fresh)

      for bad <- ["agy", "", "CODEX", 7, nil, ["codex"]] do
        assert {:error, :bad_record} = Runs.adopt(fresh, "run-1", %{record | "credential" => bad})
      end

      assert Runs.live_runs(fresh) == []
    end
  end

  test "a run past its deadline is dropped by the table itself", ctx do
    soon = DateTime.add(DateTime.utc_now(), 1)
    {:ok, _} = Runs.register(ctx.server, spec!(), soon)
    assert_eventually(fn -> Runs.live_runs(ctx.server) == [] end)
  end

  describe "commands" do
    setup ctx do
      {:ok, _} = Runs.register(ctx.server, spec!(), ctx.deadline)
      :ok
    end

    test "a pushed command is handed to the next poll", ctx do
      :ok = Runs.push_command(ctx.server, "run-1", %{"op" => "checkpoint"})
      assert {:ok, [%{"op" => "checkpoint"}]} = Runs.await_commands(ctx.server, "run-1", 100)
      assert {:ok, []} = Runs.await_commands(ctx.server, "run-1", 10)
    end

    test "a poll waits for a command", ctx do
      task = Task.async(fn -> Runs.await_commands(ctx.server, "run-1", 5_000) end)
      assert_eventually(fn -> Runs.waiting(ctx.server, "run-1") == 1 end)

      :ok = Runs.push_command(ctx.server, "run-1", %{"op" => "stop"})
      assert {:ok, [%{"op" => "stop"}]} = Task.await(task)
    end

    test "releasing the run ends a waiting poll", ctx do
      task = Task.async(fn -> Runs.await_commands(ctx.server, "run-1", 5_000) end)
      assert_eventually(fn -> Runs.waiting(ctx.server, "run-1") == 1 end)

      :ok = Runs.release(ctx.server, "run-1")
      assert {:error, :unknown_run} = Task.await(task)
    end

    test "commands for an unknown run are refused", ctx do
      assert {:error, :unknown_run} = Runs.push_command(ctx.server, "nope", %{})
    end
  end

  test "the nonce is not kept in the clear", ctx do
    {:ok, nonce} = Runs.register(ctx.server, spec!(), ctx.deadline)
    :ok = Runs.bind_pod_ip(ctx.server, "run-1", @pod_ip)

    refute inspect(:sys.get_state(ctx.server)) =~ nonce
  end

  defp assert_eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition never held")

      true ->
        receive do
        after
          20 -> assert_eventually(fun, tries - 1)
        end
    end
  end
end
