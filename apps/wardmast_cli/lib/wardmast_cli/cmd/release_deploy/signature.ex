defmodule WardmastCli.Cmd.ReleaseDeploy.Signature do
  @moduledoc """
  Opt-in verification (`ward server deploy --verify-signature`) of a release
  tarball's cosign keyless signature before anything is unpacked or swapped.

  The release workflow signs every asset with `cosign sign-blob --bundle
  <asset>.sigstore.json`. This module downloads the tarball's bundle and runs
  `cosign verify-blob`, pinning the certificate identity to the release
  workflow of the repo the release came from and the GitHub Actions OIDC
  issuer. Any failure (no cosign, no bundle, bad signature) aborts the deploy.

  Tests substitute the cosign call through the `:bd9_cosign` process-dict seam
  (`fn args -> {output, exit_code} end`).
  """

  alias WardmastCli.Output

  @issuer "https://token.actions.githubusercontent.com"

  @doc "Name of the signature bundle published next to `asset_name`."
  @spec bundle_name(String.t()) :: String.t()
  def bundle_name(asset_name), do: asset_name <> ".sigstore.json"

  @doc "Regexp (cosign `--certificate-identity-regexp`) matching the release workflow of `repo`."
  @spec identity_regexp(String.t()) :: String.t()
  def identity_regexp(repo) do
    # GitHub owner/repo names are case-insensitive while workflow path and refs are strict.
    "^https://github\\.com/(?i:" <>
      Regex.escape(repo) <>
      ")/\\.github/workflows/release\\.yml@refs/(tags/v.+|heads/main)$"
  end

  @doc "Verify `bytes` against `bundle`; dies (refusing the deploy) unless it verifies."
  @spec verify!(binary(), binary(), String.t()) :: :ok
  def verify!(bytes, bundle, repo) do
    dir = Path.join(System.tmp_dir!(), "ward-sig-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      blob = Path.join(dir, "artifact")
      bundle_path = Path.join(dir, "artifact.sigstore.json")
      File.write!(blob, bytes)
      File.write!(bundle_path, bundle)

      args = [
        "verify-blob",
        "--bundle",
        bundle_path,
        "--certificate-identity-regexp",
        identity_regexp(repo),
        "--certificate-oidc-issuer",
        @issuer,
        blob
      ]

      run_cosign(args)
    after
      # `Output.die/2` halts, so clean up before reporting, not after.
      File.rm_rf(dir)
    end
    |> case do
      {_out, 0} ->
        :ok

      {out, code} ->
        Output.die(
          "signature verification failed (cosign exit #{code}) — refusing to deploy",
          "#{String.trim(to_string(out))}\nThe artifact is not signed by #{repo}'s release workflow."
        )
    end
  end

  # `bin` comes from `System.find_executable/1`, and `System.cmd/3` execs it
  # directly (no shell), so the args cannot be reinterpreted as syntax.
  # sobelow_skip ["CI.System"]
  defp run_cosign(args) do
    case Process.get(:bd9_cosign) do
      fun when is_function(fun, 1) ->
        fun.(args)

      _ ->
        case System.find_executable("cosign") do
          nil ->
            Output.die(
              "--verify-signature needs `cosign` on PATH",
              "Install it from https://docs.sigstore.dev/cosign/ or deploy without the flag."
            )

          _bin ->
            System.cmd("cosign", args, stderr_to_stdout: true)
        end
    end
  end
end
