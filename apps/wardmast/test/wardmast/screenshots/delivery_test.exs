defmodule Wardmast.Screenshots.DeliveryTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Attachments
  alias Wardmast.Attachments.Attachment
  alias Wardmast.Repo
  alias Wardmast.Screenshots.Config
  alias Wardmast.Screenshots.Delivery
  alias Wardmast.Tasks.Issue
  alias Wardmast.Tasks.Workspace

  @moduletag :tmp_dir

  # A forge double: records what it was asked to host (and with which opts) and keeps the
  # description in an Agent. `hosting` is `:ok` or `{:error, reason}`.
  defmodule FakeForge do
    @moduledoc false
    def agent, do: :persistent_term.get({__MODULE__, :agent})

    def host_images(_ref, images, opts) do
      Agent.update(agent(), &Map.update!(&1, :hosted, fn h -> h ++ [{images, opts}] end))

      case Agent.get(agent(), & &1.hosting) do
        :ok ->
          {:ok, Map.new(images, fn i -> {i.name, {:ok, "https://img.test/" <> i.name}} end)}

        {:error, reason} ->
          {:error, reason}
      end
    end

    def get_description(_ref), do: {:ok, Agent.get(agent(), & &1.description)}

    def update_description(_ref, body) do
      Agent.update(agent(), &%{&1 | description: body})
      :ok
    end
  end

  defp chunk(type, data), do: <<byte_size(data)::32, type::binary, data::binary, 0::32>>

  # A png that carries a metadata chunk (so the re-encode is observable); `salt` varies the bytes.
  defp png(salt, w \\ 4, h \\ 3) do
    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      chunk("IHDR", <<w::32, h::32, 8, 6, 0, 0, 0>>) <>
      chunk("tEXt", "Comment\0SECRET-META") <>
      chunk("IDAT", "pixels-" <> salt) <> chunk("IEND", <<>>)
  end

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:wardmast, :attachments)
    Application.put_env(:wardmast, :attachments, root: Path.join(dir, "attachments"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:wardmast, :attachments, previous),
        else: Application.delete_env(:wardmast, :attachments)
    end)

    agent =
      start_supervised!(
        {Agent, fn -> %{description: "Worker summary", hosting: :ok, hosted: []} end}
      )

    :persistent_term.put({FakeForge, :agent}, agent)
    on_exit(fn -> :persistent_term.erase({FakeForge, :agent}) end)

    {:ok, ws} = Ash.create(Workspace, %{name: "dlv-ws", prefix: "dlv"})
    {:ok, issue} = Ash.create(Issue, %{title: "ui", workspace_id: ws.id, acceptance: "- ac"})

    issue =
      issue
      |> Ash.Changeset.for_update(:update, %{})
      |> Ash.Changeset.force_change_attribute(:state, :active)
      |> Ash.update!()

    {:ok, agent: agent, issue: issue, out: Path.join(dir, "out")}
  end

  # A capture result in `Capture.result/0`'s shape, with the image files on disk.
  defp result(issue, out, opts \\ []) do
    File.mkdir_p!(out)
    head = Keyword.get(opts, :head, "head1111111")
    scan = Keyword.get(opts, :scan, :clean)
    salt = Keyword.get(opts, :salt, "a")

    side = fn name, data ->
      file = Path.join(out, "#{head}-#{name}")
      File.write!(file, data)

      base = %{
        status: :ok,
        file: file,
        name: name,
        sha256: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower),
        bytes: byte_size(data)
      }

      if scan == :missing, do: base, else: Map.put(base, :scan, scan)
    end

    pair = fn id, before, after_ ->
      %{
        id: id,
        title: id,
        viewport: "desktop",
        theme: "light",
        label: "#{id} · desktop · light",
        kind: :changed,
        before: before,
        after: after_
      }
    end

    pairs = [
      pair.(
        "edit-modal",
        side.("edit-modal-desktop-light-before.png", png("b" <> salt)),
        side.("edit-modal-desktop-light-after.png", png("a" <> salt))
      ),
      pair.(
        "settings",
        %{status: :absent, reason: "new at this commit"},
        side.("settings-desktop-light-after.png", png("s" <> salt))
      )
    ]

    %{
      task_id: issue.id,
      base_sha: "base2222222",
      head_sha: head,
      pairs: pairs,
      boots: [],
      notes: nil,
      out_dir: out,
      manifest_path: Path.join(out, "capture.json")
    }
  end

  defp ctx(issue, extra \\ %{}) do
    Map.merge(%{task_id: issue.id, adapter: FakeForge, mr_ref: "#7", config: %Config{}}, extra)
  end

  defp hosted(agent), do: Agent.get(agent, & &1.hosted)
  defp description(agent), do: Agent.get(agent, & &1.description)
  defp attachments(issue), do: Attachments.list(issue.id)

  describe "a clean capture" do
    test "posts the pairs to the PR and attaches every image to the ticket", c do
      res = result(c.issue, c.out)

      assert {:ok, %{posted: 2, attached: 3, pruned: 0}} = Delivery.deliver(res, ctx(c.issue))

      # Poster.post ran with the capture's pairs: hosted images + a description table.
      assert [{images, opts}] = hosted(c.agent)
      assert length(images) == 3
      assert opts.task_id == c.issue.id
      assert opts.head_sha == "head1111111"
      assert opts.public_repo_ok == false

      d = description(c.agent)
      assert d =~ "Worker summary"
      assert d =~ "https://img.test/"
      assert d =~ "new at this commit"

      # create_capture ran per image, with provenance.
      rows = attachments(c.issue)
      assert length(rows) == 3
      assert Enum.all?(rows, &(&1.source == "arbiter-capture"))
      assert Enum.all?(rows, &(&1.head_sha == "head1111111" and &1.base_sha == "base2222222"))
      assert rows |> Enum.map(& &1.role) |> Enum.sort() == ["after", "after", "before"]
      assert Enum.any?(rows, &(&1.shot_id == "settings" and &1.viewport == "desktop"))
    end

    test "what leaves is the re-encoded image, without its metadata", c do
      assert {:ok, _} = Delivery.deliver(result(c.issue, c.out), ctx(c.issue))

      [{images, _}] = hosted(c.agent)
      refute Enum.any?(images, &(&1.data =~ "SECRET-META"))
      assert Enum.all?(images, &(&1.data =~ "IDAT"))

      for row <- attachments(c.issue) do
        {:ok, blob} = Attachments.read_blob(row)
        refute blob =~ "SECRET-META"
      end
    end

    test "no PR yet: the ticket still gets its attachments and nothing is posted", c do
      assert {:ok, %{posted: nil, attached: 3}} =
               Delivery.deliver(result(c.issue, c.out), ctx(c.issue, %{mr_ref: nil}))

      assert hosted(c.agent) == []
      assert length(attachments(c.issue)) == 3
    end

    test "delivering the same head twice does not attach twice", c do
      res = result(c.issue, c.out)
      assert {:ok, %{attached: 3}} = Delivery.deliver(res, ctx(c.issue))
      assert {:ok, %{attached: 0}} = Delivery.deliver(res, ctx(c.issue))
      assert length(attachments(c.issue)) == 3
    end
  end

  describe "the data-safety scan gates every upload (fails closed)" do
    for {label, scan} <- [
          {"a capture with no scan result", :missing},
          {"an unknown scan result", :unknown},
          {"a failed scan", :failed},
          {"a withheld-looking scan", {:withheld, "email-domain"}}
        ] do
      test "#{label} uploads and attaches nothing", c do
        res = result(c.issue, c.out, scan: unquote(Macro.escape(scan)))

        assert {:error, {:scan_not_clean, _}} = Delivery.deliver(res, ctx(c.issue))

        assert hosted(c.agent) == []
        assert description(c.agent) == "Worker summary"
        assert attachments(c.issue) == []
      end
    end

    test "one unscanned image blocks the whole capture, clean siblings included", c do
      res = result(c.issue, c.out)
      [first, second] = res.pairs
      tainted = %{second | after: Map.delete(second.after, :scan)}

      assert {:error, {:scan_not_clean, _}} =
               Delivery.deliver(%{res | pairs: [first, tainted]}, ctx(c.issue))

      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
    end

    test "an image that changed on disk after the scan is not published", c do
      res = result(c.issue, c.out)
      File.write!(hd(res.pairs).after.file, png("swapped-after-scan"))

      assert {:error, {:scan_not_clean, _}} = Delivery.deliver(res, ctx(c.issue))
      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
    end
  end

  describe "ingress checks per image" do
    test "an image that is not a png/webp/jpg is replaced by a text cell; the rest ships", c do
      res = result(c.issue, c.out)
      [first, second] = res.pairs
      File.write!(first.before.file, "<svg xmlns='http://www.w3.org/2000/svg'/>")
      sha = :crypto.hash(:sha256, File.read!(first.before.file)) |> Base.encode16(case: :lower)
      first = put_in(first.before.sha256, sha)

      assert {:ok, %{attached: 2}} =
               Delivery.deliver(%{res | pairs: [first, second]}, ctx(c.issue))

      assert description(c.agent) =~ "image rejected"
      assert [{images, _}] = hosted(c.agent)
      assert length(images) == 2
    end

    test "an over-dimension image is rejected before upload", c do
      res = result(c.issue, c.out)
      [first, second] = res.pairs
      big = png("big", 9000, 10)
      File.write!(first.after.file, big)
      sha = :crypto.hash(:sha256, big) |> Base.encode16(case: :lower)
      first = put_in(first.after.sha256, sha)

      assert {:ok, %{attached: 2}} =
               Delivery.deliver(%{res | pairs: [first, second]}, ctx(c.issue))

      assert description(c.agent) =~ "image rejected"
    end
  end

  describe "per-capture caps reject the capture whole" do
    test "more than max_images images", c do
      res = result(c.issue, c.out)
      config = %Config{limits: Map.put(%Config{}.limits, "max_images", 2)}

      assert {:error, {:capture_too_large, msg}} =
               Delivery.deliver(res, ctx(c.issue, %{config: config}))

      assert msg =~ "3 images"
      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
      # a UI change never ends in silence: the PR says why there are no images
      assert description(c.agent) =~ "capture over its limits"
    end

    test "more than max_capture_bytes bytes", c do
      res = result(c.issue, c.out)
      config = %Config{limits: Map.put(%Config{}.limits, "max_capture_bytes", 100)}

      assert {:error, {:capture_too_large, _}} =
               Delivery.deliver(res, ctx(c.issue, %{config: config}))

      assert hosted(c.agent) == []
      assert attachments(c.issue) == []
    end

    test "the defaults are 40 images and 24 MiB" do
      assert %Config{}.limits["max_images"] == 40
      assert %Config{}.limits["max_capture_bytes"] == 24 * 1024 * 1024
    end
  end

  describe "hosting gates" do
    test "public_repo_ok defaults to off and is passed to the forge as configured", c do
      assert {:ok, _} = Delivery.deliver(result(c.issue, c.out), ctx(c.issue))
      assert [{_, %{public_repo_ok: false}}] = hosted(c.agent)

      config = %Config{hosting: Map.put(%Config{}.hosting, "public_repo_ok", true)}

      assert {:ok, _} =
               Delivery.deliver(
                 result(c.issue, c.out, head: "head3333333", salt: "z"),
                 ctx(c.issue, %{config: config})
               )

      assert [_, {_, %{public_repo_ok: true}}] = hosted(c.agent)
    end

    test "a public (or unreadable) repo posts no image, raises public_repo_blocked, keeps the attachments",
         c do
      Agent.update(c.agent, &%{&1 | hosting: {:error, :public_repo_blocked}})

      assert {:ok, %{attached: 3}} = Delivery.deliver(result(c.issue, c.out), ctx(c.issue))

      d = description(c.agent)
      refute d =~ "https://img.test/"
      refute d =~ "<img"
      assert d =~ "public_repo_blocked"

      issue = Ash.get!(Issue, c.issue.id)
      assert issue.attention_cause == :screenshot_public_repo_blocked
      assert length(attachments(c.issue)) == 3
    end

    test "any other hosting failure raises hosting_blocked", c do
      Agent.update(c.agent, &%{&1 | hosting: {:error, "HTTP 403"}})

      assert {:ok, %{attached: 3}} = Delivery.deliver(result(c.issue, c.out), ctx(c.issue))

      assert Ash.get!(Issue, c.issue.id).attention_cause == :screenshot_hosting_blocked
    end

    test "both causes are owned by the coordinator" do
      table = Wardmast.Tasks.Lifecycle.Attention.table()

      for cause <- [:screenshot_hosting_blocked, :screenshot_public_repo_blocked] do
        assert Enum.any?(table, &(&1.cause == cause and &1.owner == :coordinator))
        assert cause in Wardmast.Tasks.Lifecycle.Attention.causes()
      end
    end
  end

  describe "retention: the latest 2 head sets" do
    test "an older head's attachments are pruned (blob gone, row kept)", c do
      for {head, salt} <- [{"head-aaaa", "1"}, {"head-bbbb", "2"}, {"head-cccc", "3"}] do
        res = result(c.issue, c.out, head: head, salt: salt)
        assert {:ok, _} = Delivery.deliver(res, ctx(c.issue, %{mr_ref: nil}))
      end

      rows = Repo.all(Attachment)
      by_head = Enum.group_by(rows, & &1.head_sha)

      assert Enum.all?(by_head["head-aaaa"], &(&1.pruned_at != nil))
      assert Enum.all?(by_head["head-bbbb"], &is_nil(&1.pruned_at))
      assert Enum.all?(by_head["head-cccc"], &is_nil(&1.pruned_at))

      assert Enum.all?(by_head["head-aaaa"], &(Attachments.read_blob(&1) == {:error, :pruned}))
      assert Enum.all?(by_head["head-cccc"], &match?({:ok, _}, Attachments.read_blob(&1)))
    end

    test "hand-attached images are never pruned by the capture retention", c do
      {:ok, hand} =
        Attachments.create(c.issue, %{data: png("hand")}, source: "worker")

      for {head, salt} <- [{"h1", "1"}, {"h2", "2"}, {"h3", "3"}] do
        Delivery.deliver(
          result(c.issue, c.out, head: head, salt: salt),
          ctx(c.issue, %{mr_ref: nil})
        )
      end

      assert Repo.get!(Attachment, hand.id).pruned_at == nil
    end
  end
end
