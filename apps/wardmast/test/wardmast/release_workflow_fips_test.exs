defmodule Wardmast.ReleaseWorkflowFipsTest do
  @moduledoc """
  Structure of the `build-fips` and `publish-oci-fips` jobs in
  `.github/workflows/release.yml` (BND-7): produces `wardmast-<tag>-fips.tar.gz`
  and `wardmast-controller:<ver>-fips` with OpenSSL 3.5.9 FIPS provider,
  smoke-boots with `WARDMAST_FIPS=1` to prove `crypto:info_fips() == enabled`
  via the doctor check, and leaves the standard Linux release untouched.
  """
  use ExUnit.Case, async: true

  @path Path.expand("../../../../.github/workflows/release.yml", __DIR__)

  setup_all do
    raw = File.read!(@path)
    {:ok, wf} = YamlElixir.read_from_string(raw)
    %{raw: raw, jobs: wf["jobs"]}
  end

  defp run_text(job), do: Enum.map_join(job["steps"], "\n", &"#{&1["name"]}\n#{&1["run"]}")

  test "build-fips runs on redhat/ubi8 after build", %{jobs: jobs} do
    job = jobs["build-fips"]
    assert job["runs-on"] == "ubuntu-latest"
    assert job["container"] == %{"image" => "redhat/ubi8"}
    assert job["needs"] == "build"
    assert job["permissions"] == %{"contents" => "write"}
    assert job["env"]["WARDMAST_FIPS_BUILD"] == "1"
  end

  test "build-fips builds OTP with scripts/build-release-otp.sh --fips and separate cache", %{
    jobs: jobs
  } do
    job = jobs["build-fips"]
    text = run_text(job)
    assert text =~ "scripts/build-release-otp.sh --fips"

    cache = Enum.find(job["steps"], &(to_string(&1["uses"]) =~ "actions/cache"))
    assert cache["with"]["key"] =~ "otp-fips-"
    assert cache["with"]["key"] =~ "hashFiles('scripts/build-release-otp.sh')"
  end

  test "build-fips packages wardmast-<tag>-fips.tar.gz, checks portability, and smoke-boots with WARDMAST_FIPS=1",
       %{jobs: jobs} do
    job = jobs["build-fips"]
    text = run_text(job)

    assert text =~ "wardmast-${TAG}-fips.tar.gz"
    assert text =~ "scripts/check-release-no-symlinks.sh"
    assert text =~ "scripts/check-release-glibc.sh --baseline 2.28"
    assert text =~ "scripts/check-release-shared-libs.sh"
    assert text =~ "python3"
    assert text =~ "WARDMAST_FIPS=1"
    assert text =~ "crypto:info_fips() == enabled"
    assert text =~ "/login?token=smoke"
    assert text =~ "set-cookie: _wardmast_web_key="
    assert text =~ "WardmastWeb.Endpoint.session_signing_salt()"
    assert text =~ "Application.fetch_env!(WardmastWeb.Endpoint)"
    assert text =~ "WardmastWeb.Application.apply_fips_live_view()"
    assert text =~ "Application.ensure_all_started(:plug_crypto)"
    refute text =~ "Phoenix.LiveView.Utils.salt!(WardmastWeb.Endpoint)"

    publish = Enum.find(job["steps"], &(to_string(&1["uses"]) =~ "action-gh-release"))
    assert publish["with"]["files"] =~ "${{ env.TARBALL }}.sha256"
  end

  test "publish-oci-fips publishes the -fips controller image", %{jobs: jobs} do
    job = jobs["publish-oci-fips"]
    assert job["needs"] == ["build", "build-fips"]

    push_step =
      Enum.find(job["steps"], &(to_string(&1["uses"]) =~ "docker/build-push-action"))

    assert push_step["with"]["tags"] =~ "${{ env.VERSION }}-fips"
    assert push_step["with"]["tags"] =~ "${{ env.TAG }}-fips"
  end

  test "standard build and publish-oci jobs remain unchanged", %{jobs: jobs} do
    assert jobs["build"]["env"]["WARDMAST_FIPS_BUILD"] == nil
    assert run_text(jobs["build"]) =~ "arbiter-${TAG}-linux.tar.gz"
    refute run_text(jobs["build"]) =~ "--fips"
    assert jobs["publish-oci"]["needs"] == "build"
  end

  describe "fips.yml non-publishing PR/dispatch workflow" do
    @fips_workflow Path.expand("../../../../.github/workflows/fips.yml", __DIR__)

    test "triggers on pull_request paths covering FIPS files and workflow_dispatch, never publishes" do
      assert File.exists?(@fips_workflow)
      raw = File.read!(@fips_workflow)
      {:ok, wf} = YamlElixir.read_from_string(raw)

      pr_paths = get_in(wf, ["on", "pull_request", "paths"]) || []
      assert "scripts/build-release-otp.sh" in pr_paths
      assert "scripts/check-release-shared-libs.sh" in pr_paths
      assert ".github/workflows/release.yml" in pr_paths
      assert ".github/workflows/fips.yml" in pr_paths
      assert "rel/env.sh.eex" in pr_paths
      assert "apps/wardmast_release_env/lib/wardmast/fips.ex" in pr_paths

      assert is_map(get_in(wf, ["on", "workflow_dispatch"]))
      assert wf["permissions"] == %{"contents" => "read"}

      refute raw =~ "action-gh-release"
      refute raw =~ "push: true"
      refute raw =~ "docker push"
    end

    test "runs the full build-fips verify/lib-check/smoke pipeline and pins match release.yml", %{
      raw: release_raw
    } do
      raw = File.read!(@fips_workflow)
      {:ok, wf} = YamlElixir.read_from_string(raw)
      {:ok, release_wf} = YamlElixir.read_from_string(release_raw)

      assert wf["env"]["RUST_VERSION"] == release_wf["env"]["RUST_VERSION"]
      assert raw =~ ~r/ELIXIR_VERSION="1\.20\.4"/
      assert raw =~ ~r/OTP_MAJOR="29"/

      job = wf["jobs"]["build-fips"]
      assert job["runs-on"] == "ubuntu-latest"
      assert job["container"] == %{"image" => "redhat/ubi8"}
      assert job["env"]["WARDMAST_FIPS_BUILD"] == "1"

      text = run_text(job)
      assert text =~ "scripts/build-release-otp.sh --fips"
      assert text =~ "scripts/check-release-no-symlinks.sh"
      assert text =~ "scripts/check-release-glibc.sh --baseline 2.28"
      assert text =~ "scripts/check-release-shared-libs.sh"
      assert text =~ "WARDMAST_FIPS=1"
      assert text =~ "crypto:info_fips() == enabled"
      assert text =~ "/login?token=smoke"
      assert text =~ "set-cookie: _wardmast_web_key="
      assert text =~ "WardmastWeb.Endpoint.session_signing_salt()"
      assert text =~ "Application.fetch_env!(WardmastWeb.Endpoint)"
      assert text =~ "WardmastWeb.Application.apply_fips_live_view()"
      assert text =~ "Application.ensure_all_started(:plug_crypto)"
      refute text =~ "Phoenix.LiveView.Utils.salt!(WardmastWeb.Endpoint)"
      assert text =~ "mix wardmast.containerfile controller --pin"

      img_job = wf["jobs"]["controller-image-fips"]
      assert img_job["needs"] == "build-fips"
      img_text = run_text(img_job)
      assert img_text =~ "docker buildx build"
      assert img_text =~ "--load"
      assert img_text =~ "WARDMAST_FIPS=1"
    end
  end
end
