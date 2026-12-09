defmodule Wardmast.FipsBootTest do
  @moduledoc """
  Verifies that booting with `WARDMAST_FIPS=1` on a non-FIPS build fails fast
  with a clear error, both in `rel/env.sh.eex` and at Elixir boot (`config/runtime.exs`).
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @env_sh Path.join(@root, "rel/env.sh.eex")
  @moduletag :tmp_dir

  test "rel/env.sh.eex fails fast with WARDMAST_FIPS=1 when no FIPS provider is bundled", %{
    tmp_dir: dir
  } do
    rel_root = Path.join(dir, "rel")
    File.mkdir_p!(Path.join(rel_root, "releases"))
    File.write!(Path.join(rel_root, "releases/COOKIE"), "cookie")

    rendered =
      @env_sh
      |> File.read!()
      |> EEx.eval_string(assigns: [release: %{name: "wardmast"}])

    script = Path.join(dir, "env.sh")
    File.write!(script, rendered)

    {out, status} =
      System.cmd(
        "sh",
        [
          "-e",
          "-c",
          "RELEASE_ROOT=#{inspect(rel_root)} WARDMAST_DATA_HOME=#{inspect(dir)} . #{inspect(script)}"
        ],
        env: [{"WARDMAST_FIPS", "1"}],
        stderr_to_stdout: true
      )

    assert status != 0
    assert out =~ "WARDMAST_FIPS=1 requested"
    assert out =~ "does not bundle the OpenSSL FIPS provider"
  end

  test "rel/env.sh.eex exports OPENSSL_CONF, OPENSSL_MODULES, and -crypto fips_mode true on a FIPS release",
       %{tmp_dir: dir} do
    rel_root = Path.join(dir, "rel")
    File.mkdir_p!(Path.join(rel_root, "releases"))
    File.mkdir_p!(Path.join(rel_root, "openssl/ossl-modules"))
    File.write!(Path.join(rel_root, "releases/COOKIE"), "cookie")
    File.write!(Path.join(rel_root, "openssl/openssl.cnf"), "openssl_conf = openssl_init\n")
    File.write!(Path.join(rel_root, "openssl/ossl-modules/fips.so"), "FIPS")

    rendered =
      @env_sh
      |> File.read!()
      |> EEx.eval_string(assigns: [release: %{name: "wardmast"}])

    script = Path.join(dir, "env.sh")
    File.write!(script, rendered)

    {out, 0} =
      System.cmd(
        "sh",
        [
          "-e",
          "-c",
          """
          RELEASE_ROOT=#{inspect(rel_root)} WARDMAST_DATA_HOME=#{inspect(dir)} . #{inspect(script)}
          printf 'CONF=%s\nMODULES=%s\nOPTS=%s\n' "$OPENSSL_CONF" "$OPENSSL_MODULES" "$ELIXIR_ERL_OPTIONS"
          """
        ],
        env: [{"WARDMAST_FIPS", "1"}],
        stderr_to_stdout: true
      )

    assert out =~ "CONF=#{rel_root}/openssl/openssl.cnf"
    assert out =~ "MODULES=#{rel_root}/openssl/ossl-modules"
    assert out =~ "-crypto fips_mode true"
  end

  test "Elixir boot (config/runtime.exs) fails fast with WARDMAST_FIPS=1 on a non-FIPS OTP build" do
    # Only run the real subprocess boot check when this host OTP is non-FIPS.
    if :crypto.info_fips() == :not_supported do
      ebins =
        Path.join(@root, "_build/test/lib/*/ebin")
        |> Path.wildcard()
        |> Enum.flat_map(&["-pa", &1])

      script = """
      Code.eval_file(#{inspect(Path.join(@root, "config/runtime.exs"))})
      IO.puts(:should_not_reach)
      """

      {out, status} =
        System.cmd(
          "elixir",
          ebins ++ ["-e", script],
          env: [{"WARDMAST_FIPS", "1"}],
          stderr_to_stdout: true
        )

      assert status != 0

      assert out =~
               "WARDMAST_FIPS=1 was set, but Erlang/OTP :crypto was built without FIPS support"

      refute out =~ "should_not_reach"
    end
  end
end
