defmodule WardmastCli.UserDocsTest do
  @moduledoc """
  Guards `docs/user/` (the end-user guide): every page is in the index, every
  relative link resolves, every `ward` command it shows names a real verb, and
  nothing installation-specific or deprecated leaks in.
  """
  use ExUnit.Case, async: true

  alias WardmastCli.Cmd.Issue
  alias WardmastCli.Verbs

  @dir Path.expand("../../../../docs/user", __DIR__)
  @pages @dir |> Path.join("*.md") |> Path.wildcard() |> Enum.sort()

  defp read(page), do: File.read!(page)

  test "the guide has the required pages" do
    names = Enum.map(@pages, &Path.basename/1)

    for required <-
          ~w(index install first-run repos-and-trackers providers-and-accounts
             running-and-reviewing backup-and-key-recovery upgrade troubleshooting) do
      assert "#{required}.md" in names, "missing docs/user/#{required}.md"
    end
  end

  test "the index links every other page" do
    index = read(Path.join(@dir, "index.md"))

    for page <- @pages, Path.basename(page) != "index.md" do
      assert index =~ "](#{Path.basename(page)})", "index.md does not link #{Path.basename(page)}"
    end
  end

  test "every relative link resolves to a file" do
    for page <- @pages,
        [_, target] <- Regex.scan(~r/\]\(([^)#\s]+)(?:#[^)]*)?\)/, read(page)),
        not String.starts_with?(target, ["http://", "https://", "mailto:"]) do
      assert File.exists?(Path.expand(target, @dir)),
             "#{Path.basename(page)} links to missing #{target}"
    end
  end

  test "every ward command shown names a real verb" do
    known = ["help" | Verbs.known_verbs()]

    for page <- @pages,
        [_, tail] <-
          Regex.scan(~r/(?:^|[\s`$(])ward ([a-z][a-z-]*)(?: ([a-z][a-z-]*))?/m, read(page)),
        verb = tail,
        verb not in ["is", "in", "on", "to", "and", "or", "the", "a", "itself", "cannot", "will"] do
      assert verb in known, "#{Path.basename(page)}: `ward #{verb}` is not a verb"
    end
  end

  test "every ward ticket subcommand shown exists" do
    subs = Issue.subcommands()

    for page <- @pages,
        [_, sub] <- Regex.scan(~r/ward ticket ([a-z][a-z-]*)/, read(page)),
        sub not in ["is", "in", "and", "or"] do
      assert sub in subs, "#{Path.basename(page)}: `ward ticket #{sub}` does not exist"
    end
  end

  test "no installation-specific names, hosts or deprecated product names" do
    for page <- @pages do
      text = read(page)
      refute text =~ ~r{/home/|/Users/[a-z]+/|ryan}i, "#{Path.basename(page)} has a personal path"

      # The one place that documents the pre-rename compatibility path.
      unless Path.basename(page) == "upgrade.md" do
        stripped = Regex.replace(~r/\]\([^)]*\)/, text, "]")
        refute stripped =~ ~r/arbiter/i, "#{Path.basename(page)} names the old product"
        refute stripped =~ ~r/\barb\b/, "#{Path.basename(page)} uses the old CLI name"
      end
    end
  end
end
