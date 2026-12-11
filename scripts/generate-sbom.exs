# Generate (and self-check) a CycloneDX 1.5 JSON SBOM for a Wardmast release.
#
#   elixir -pa _build/prod/lib/jason/ebin scripts/generate-sbom.exs --out sbom.cdx.json \
#       [--release-dir _build/prod/rel/wardmast] [--tag v1.2.3] [--require-release]
#   elixir -pa _build/prod/lib/jason/ebin scripts/generate-sbom.exs --check sbom.cdx.json
#
# Covers: Hex deps (mix.lock), the Erlang/OTP + ERTS the release bundles, bundled
# native libraries (OpenSSL linked into :crypto, the SQLite amalgamation inside
# exqlite, and every ELF shared object found in the release tree), and JS
# assets (npm lockfiles + the vendored files under apps/wardmast_web/assets).
#
# `--check` re-reads a generated file and fails unless it parses and carries
# at least one Hex dep, the OTP runtime, and the SQLite + OpenSSL libraries.
# The release workflow runs it right after generation; ci.yml runs it too.

defmodule Sbom do
  @moduledoc false

  def main(argv) do
    {opts, _, _} =
      OptionParser.parse(argv,
        strict: [
          out: :string,
          check: :string,
          release_dir: :string,
          tag: :string,
          require_release: :boolean
        ]
      )

    cond do
      opts[:check] -> check(opts[:check])
      opts[:out] -> generate(opts)
      true -> die("usage: generate-sbom.exs --out FILE | --check FILE")
    end
  end

  # ---- generation --------------------------------------------------------

  defp generate(opts) do
    release_dir = opts[:release_dir]

    if opts[:require_release] && !(release_dir && File.dir?(release_dir)) do
      die("--require-release: release dir #{inspect(release_dir)} not found")
    end

    tag = opts[:tag] || "unreleased"

    components =
      hex_components() ++
        runtime_components() ++
        native_components(release_dir) ++
        npm_components() ++ vendored_js_components()

    bom = %{
      "bomFormat" => "CycloneDX",
      "specVersion" => "1.5",
      "serialNumber" => "urn:uuid:" <> uuid(),
      "version" => 1,
      "metadata" => %{
        "timestamp" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
        "component" => %{
          "type" => "application",
          "bom-ref" => "wardmast",
          "name" => "wardmast",
          "version" => tag
        },
        "tools" => [%{"name" => "scripts/generate-sbom.exs"}]
      },
      "components" => components |> Enum.uniq_by(& &1["bom-ref"]) |> Enum.sort_by(& &1["bom-ref"])
    }

    File.write!(opts[:out], Jason.encode!(bom, pretty: true) <> "\n")
    check(opts[:out])
    IO.puts("wrote #{opts[:out]} (#{length(bom["components"])} components)")
  end

  defp hex_components do
    {lock, _} = Code.eval_file("mix.lock")

    for {name, {:hex, pkg, vsn, _inner, _mgr, _deps, _repo, outer}} <- lock do
      %{
        "type" => "library",
        "bom-ref" => "pkg:hex/#{pkg}@#{vsn}",
        "name" => to_string(name),
        "version" => vsn,
        "purl" => "pkg:hex/#{pkg}@#{vsn}",
        "hashes" => [%{"alg" => "SHA-256", "content" => outer}]
      }
    end ++ git_components(lock)
  end

  # Git deps (e.g. heroicons) are pinned by commit; list them so the SBOM
  # covers everything in mix.lock, not just Hex packages.
  defp git_components(lock) do
    for {name, {:git, url, rev, _opts}} <- lock do
      purl = "pkg:generic/#{name}@#{rev}?vcs_url=" <> URI.encode_www_form("git+#{url}@#{rev}")

      %{
        "type" => "library",
        "bom-ref" => purl,
        "name" => to_string(name),
        "version" => rev,
        "purl" => purl
      }
    end
  end

  defp runtime_components do
    otp = :erlang.system_info(:otp_release) |> to_string()
    erts = :erlang.system_info(:version) |> to_string()

    otp_full =
      Path.join([:code.root_dir() |> to_string(), "releases", otp, "OTP_VERSION"])
      |> File.read()
      |> case do
        {:ok, v} -> String.trim(v)
        _ -> otp
      end

    [
      %{
        "type" => "platform",
        "bom-ref" => "otp@#{otp_full}",
        "name" => "erlang-otp",
        "version" => otp_full,
        "purl" => "pkg:generic/erlang-otp@#{otp_full}"
      },
      %{
        "type" => "platform",
        "bom-ref" => "erts@#{erts}",
        "name" => "erts",
        "version" => erts,
        "purl" => "pkg:generic/erts@#{erts}"
      }
    ]
  end

  defp native_components(release_dir) do
    openssl =
      case :crypto.info_lib() do
        [{name, _num, text} | _] ->
          ver = text |> to_string() |> String.split() |> Enum.at(1, "unknown")

          [
            %{
              "type" => "library",
              "bom-ref" => "openssl@#{ver}",
              "name" => "openssl",
              "version" => ver,
              "description" =>
                "#{name}: #{text} (linked into the :crypto NIF at the OTP build the release bundles)",
              "purl" => "pkg:generic/openssl@#{ver}"
            }
          ]

        _ ->
          []
      end

    sqlite =
      case File.read("deps/exqlite/c_src/sqlite3.h") do
        {:ok, h} ->
          case Regex.run(~r/#define SQLITE_VERSION\s+"([^"]+)"/, h) do
            [_, v] ->
              [
                %{
                  "type" => "library",
                  "bom-ref" => "sqlite@#{v}",
                  "name" => "sqlite",
                  "version" => v,
                  "description" => "SQLite amalgamation compiled into the exqlite NIF",
                  "purl" => "pkg:generic/sqlite@#{v}"
                }
              ]

            _ ->
              []
          end

        _ ->
          []
      end

    openssl ++ sqlite ++ shared_objects(release_dir)
  end

  # Every ELF file in the release tree (magic \x7fELF), with its hash.
  defp shared_objects(nil), do: []

  defp shared_objects(dir) do
    if File.dir?(dir) do
      Path.wildcard(Path.join(dir, "**/*"), match_dot: true)
      |> Enum.filter(&(File.regular?(&1) and elf?(&1)))
      |> Enum.map(fn path ->
        rel = Path.relative_to(path, dir)

        %{
          "type" => "file",
          "bom-ref" => "file:#{rel}",
          "name" => rel,
          "hashes" => [%{"alg" => "SHA-256", "content" => sha256(path)}]
        }
      end)
    else
      []
    end
  end

  defp elf?(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, 4)) do
      {:ok, <<0x7F, "ELF">>} -> true
      _ -> false
    end
  end

  defp npm_components do
    for lock <-
          Path.wildcard("apps/*/priv/capture/package-lock.json") ++
            Path.wildcard("apps/*/assets/package-lock.json"),
        {path, meta} <- Jason.decode!(File.read!(lock))["packages"] || %{},
        path != "",
        vsn = meta["version"],
        vsn != nil do
      name = path |> String.split("node_modules/") |> List.last()
      hashes = if meta["integrity"], do: [%{"alg" => "SHA-512", "content" => integrity(meta)}]

      %{
        "type" => "library",
        "bom-ref" => "pkg:npm/#{name}@#{vsn}",
        "name" => name,
        "version" => vsn,
        "purl" => "pkg:npm/#{name}@#{vsn}"
      }
      |> then(&if(hashes, do: Map.put(&1, "hashes", hashes), else: &1))
    end
  end

  defp integrity(%{"integrity" => "sha512-" <> b64}) do
    case Base.decode64(b64) do
      {:ok, bin} -> Base.encode16(bin, case: :lower)
      _ -> b64
    end
  end

  defp integrity(%{"integrity" => other}), do: other

  defp vendored_js_components do
    for path <- Path.wildcard("apps/wardmast_web/assets/vendor/**/*.js"), File.regular?(path) do
      %{
        "type" => "file",
        "bom-ref" => "file:" <> path,
        "name" => path,
        "hashes" => [%{"alg" => "SHA-256", "content" => sha256(path)}]
      }
    end
  end

  # ---- check ---------------------------------------------------------------

  defp check(file) do
    bom =
      case Jason.decode(File.read!(file)) do
        {:ok, %{"bomFormat" => "CycloneDX", "components" => c} = b} when is_list(c) -> b
        {:ok, _} -> die("#{file}: not a CycloneDX BOM with a components list")
        {:error, e} -> die("#{file}: does not parse as JSON: #{inspect(e)}")
      end

    comps = bom["components"]
    has = fn pred -> Enum.any?(comps, pred) end
    purl? = fn c, prefix -> String.starts_with?(c["purl"] || "", prefix) end

    missing =
      [
        {"Hex deps", has.(&purl?.(&1, "pkg:hex/"))},
        {"Erlang/OTP", has.(&(&1["name"] == "erlang-otp"))},
        {"ERTS", has.(&(&1["name"] == "erts"))},
        {"SQLite", has.(&(&1["name"] == "sqlite"))},
        {"OpenSSL", has.(&(&1["name"] == "openssl"))}
      ]
      |> Enum.reject(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))

    if missing != [], do: die("#{file}: SBOM is missing #{Enum.join(missing, ", ")}")
    IO.puts("#{file}: CycloneDX SBOM parses (#{length(comps)} components)")
  end

  defp sha256(path), do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)

  defp uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    c = Bitwise.bor(Bitwise.band(c, 0x0FFF), 0x4000)
    d = Bitwise.bor(Bitwise.band(d, 0x3FFF), 0x8000)

    :io_lib.format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", [a, b, c, d, e])
    |> IO.iodata_to_binary()
  end

  defp die(msg) do
    IO.puts(:stderr, "generate-sbom: #{msg}")
    System.halt(1)
  end
end

Sbom.main(System.argv())
