defmodule WardmastCli.Cmd.ReleaseDeploy.SignatureTest do
  use WardmastCli.CliCase, async: true

  alias WardmastCli.Cmd.ReleaseDeploy.Signature

  @tag_subject "https://github.com/Wardmast/wardmast/.github/workflows/release.yml@refs/tags/v0.6.58"
  @main_subject "https://github.com/Wardmast/wardmast/.github/workflows/release.yml@refs/heads/main"

  defp matches?(pattern, subject) do
    pattern
    |> Regex.compile!()
    |> Regex.match?(subject)
  end

  describe "identity_regexp/1" do
    test "matches the release workflow identity regardless of owner/repo case" do
      for slug <- [
            "wardmast/wardmast",
            "Wardmast/wardmast",
            "WARDMAST/WARDMAST",
            "wArDmAsT/WaRdMaSt"
          ] do
        pattern = Signature.identity_regexp(slug)

        assert matches?(pattern, @tag_subject),
               "expected #{slug} regexp #{pattern} to match #{@tag_subject}"

        assert matches?(pattern, @main_subject),
               "expected #{slug} regexp #{pattern} to match #{@main_subject}"

        assert matches?(
                 pattern,
                 "https://github.com/wardmast/wardmast/.github/workflows/release.yml@refs/tags/v0.6.58"
               )

        assert matches?(
                 pattern,
                 "https://github.com/WARDMAST/WardMast/.github/workflows/release.yml@refs/tags/v0.6.58"
               )
      end
    end

    test "escapes dots in owner and repo while still matching case-insensitively" do
      pattern = Signature.identity_regexp("my.org/my.repo")

      assert matches?(
               pattern,
               "https://github.com/MY.ORG/My.Repo/.github/workflows/release.yml@refs/tags/v1.0.0"
             )

      refute matches?(
               pattern,
               "https://github.com/myXorg/my.repo/.github/workflows/release.yml@refs/tags/v1.0.0"
             )

      refute matches?(
               pattern,
               "https://github.com/my.org/myXrepo/.github/workflows/release.yml@refs/tags/v1.0.0"
             )
    end

    test "rejects a different owner" do
      pattern = Signature.identity_regexp("wardmast/wardmast")

      for owner <- ["other", "wardmast-fork", "evil/wardmast"] do
        subject =
          "https://github.com/#{owner}/wardmast/.github/workflows/release.yml@refs/tags/v0.6.58"

        refute matches?(pattern, subject)
      end
    end

    test "rejects a different repo" do
      pattern = Signature.identity_regexp("wardmast/wardmast")

      for repo <- ["other", "wardmast-fork", "wardmast/extra"] do
        subject =
          "https://github.com/wardmast/#{repo}/.github/workflows/release.yml@refs/tags/v0.6.58"

        refute matches?(pattern, subject)
      end
    end

    test "rejects a different workflow file or non-canonical workflow path case" do
      pattern = Signature.identity_regexp("wardmast/wardmast")

      for path <- [
            ".github/workflows/ci.yml",
            ".github/workflows/release.yaml",
            ".github/workflows/release.yml.bak",
            "other/workflows/release.yml",
            ".github/workflows/RELEASE.YML",
            ".GITHUB/workflows/release.yml"
          ] do
        subject = "https://github.com/Wardmast/wardmast/#{path}@refs/tags/v0.6.58"
        refute matches?(pattern, subject), "expected #{subject} to be rejected"
      end
    end

    test "rejects refs other than refs/tags/v… or refs/heads/main" do
      pattern = Signature.identity_regexp("wardmast/wardmast")

      for ref <- [
            "refs/heads/feature",
            "refs/heads/Main",
            "refs/tags/0.6.58",
            "refs/tags/V0.6.58",
            "refs/tags/v",
            "refs/pull/123/merge"
          ] do
        subject =
          "https://github.com/Wardmast/wardmast/.github/workflows/release.yml@#{ref}"

        refute matches?(pattern, subject), "expected #{subject} to be rejected"
      end
    end

    test "keeps scheme and host strict" do
      pattern = Signature.identity_regexp("wardmast/wardmast")

      for origin <- [
            "http://github.com",
            "https://GITHUB.com",
            "https://evil.test/https://github.com"
          ] do
        subject =
          "#{origin}/Wardmast/wardmast/.github/workflows/release.yml@refs/tags/v0.6.58"

        refute matches?(pattern, subject), "expected #{subject} to be rejected"
      end
    end
  end

  describe "verify!/3" do
    test "passes the case-insensitive identity regexp and unchanged OIDC issuer to cosign" do
      test_pid = self()

      Process.put(:bd9_cosign, fn args ->
        send(test_pid, {:cosign, args})
        {"Verified OK", 0}
      end)

      assert :ok == Signature.verify!("tarball-bytes", "bundle-bytes", "wardmast/wardmast")

      assert_received {:cosign, args}

      assert [
               "verify-blob",
               "--bundle",
               bundle_path,
               "--certificate-identity-regexp",
               regexp,
               "--certificate-oidc-issuer",
               "https://token.actions.githubusercontent.com",
               blob_path
             ] =
               args

      assert is_binary(bundle_path)
      assert is_binary(blob_path)
      assert regexp == Signature.identity_regexp("wardmast/wardmast")
      assert matches?(regexp, @tag_subject)
    end

    test "dies when cosign exits non-zero" do
      Process.put(:bd9_cosign, fn _args ->
        {"Error: none of the expected identities matched", 1}
      end)

      {_out, err, code} =
        capture(fn -> Signature.verify!("tarball-bytes", "bundle-bytes", "wardmast/wardmast") end)

      assert code == 1
      assert err =~ "signature verification failed (cosign exit 1)"
      assert err =~ "wardmast/wardmast's release workflow"
    end
  end
end
