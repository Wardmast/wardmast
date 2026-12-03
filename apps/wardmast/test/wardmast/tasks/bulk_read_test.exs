defmodule Wardmast.Tasks.BulkReadTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Tasks.BulkRead
  alias Wardmast.Tasks.Dependencies
  alias Wardmast.Tasks.Issue
  alias Wardmast.Tasks.Workspace

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{name: "br-#{System.unique_integer([:positive])}", prefix: "br"})

    %{ws: ws}
  end

  defp ticket(ws, attrs \\ %{}) do
    {:ok, issue} =
      Ash.create(Issue, Map.merge(%{title: "t", workspace_id: ws.id, acceptance: "- ok"}, attrs))

    issue
  end

  defp count_queries(fun) do
    ref = make_ref()
    me = self()
    id = {__MODULE__, ref}

    :telemetry.attach(
      id,
      [:wardmast, :repo, :query],
      fn _e, _m, _meta, _ -> send(me, {:q, ref}) end,
      nil
    )

    try do
      result = fun.()
      {result, drain(ref, 0)}
    after
      :telemetry.detach(id)
    end
  end

  defp drain(ref, n) do
    receive do
      {:q, ^ref} -> drain(ref, n + 1)
    after
      0 -> n
    end
  end

  defp build(ws, n) do
    epic = ticket(ws, %{issue_type: :epic, title: "epic"})

    for _ <- 1..n do
      child = ticket(ws)
      {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of)
      other = ticket(ws)
      {:ok, _} = Dependencies.add(child.id, other.id, :depends_on)
      child
    end
    |> then(&{epic, &1})
  end

  test "decorate/2 returns parent_id, depends_on and blocks per ticket", %{ws: ws} do
    {epic, [child | _]} = build(ws, 2)
    {:ok, issues} = Ash.read(Issue)
    extras = BulkRead.edges(issues)

    assert extras[child.id].parent_id == epic.id
    assert [_] = extras[child.id].depends_on
    assert extras[epic.id].parent_id == nil
    assert [_ | _] = Enum.flat_map(extras, fn {_, e} -> e.blocks end)
  end

  test "query count does not grow with the number of tickets", %{ws: ws} do
    build(ws, 2)
    {:ok, small} = Ash.read(Issue)
    {_, q_small} = count_queries(fn -> BulkRead.load(small) end)

    build(ws, 8)
    {:ok, large} = Ash.read(Issue)
    assert length(large) > length(small)
    {_, q_large} = count_queries(fn -> BulkRead.load(large) end)

    assert q_small == q_large
  end

  test "load/1 gives epics child_total/child_closed", %{ws: ws} do
    {epic, _} = build(ws, 2)
    {:ok, issues} = Ash.read(Issue)
    loaded = BulkRead.load(issues)
    e = Enum.find(loaded, &(&1.id == epic.id))
    assert e.child_total == 2
    assert e.child_closed == 0
  end

  describe "more than 1,000 tickets (bd-cnqr2e)" do
    # SQLite refuses an `id = ? OR ...` chain deeper than 1000 terms. 1,100
    # children under one epic, each with a depends_on edge, hit it in
    # `ChildClosed` (loading `:to_issue` over every child edge) and in `edges/1`.
    setup %{ws: ws} do
      epic = ticket(ws, %{issue_type: :epic, title: "big epic"})
      inputs = for i <- 1..1100, do: %{title: "kid-#{i}", workspace_id: ws.id}

      %{records: kids} =
        Ash.bulk_create!(inputs, Issue, :create, return_records?: true, return_errors?: true)

      now = DateTime.utc_now()

      row = fn from, to, type, n ->
        %{
          id: Ash.UUIDv7.generate(),
          from_issue_id: from,
          to_issue_id: to,
          type: type,
          notes: "",
          created_at: DateTime.add(now, n, :millisecond),
          updated_at: now
        }
      end

      rows =
        kids
        |> Enum.with_index()
        |> Enum.flat_map(fn {kid, n} ->
          [row.(epic.id, kid.id, "parent_of", n), row.(kid.id, epic.id, "depends_on", n)]
        end)

      for chunk <- Enum.chunk_every(rows, 400),
          do: Wardmast.Repo.insert_all("dependencies", chunk)

      %{epic: epic, kids: kids}
    end

    test "load/1 gives the epic its progress", %{epic: epic} do
      assert [e] = BulkRead.load([epic])
      assert e.child_total == 1100
      assert e.child_closed == 0
    end

    test "edges/1 covers every ticket", %{epic: epic, kids: kids} do
      edges = BulkRead.edges([epic | kids])
      assert length(edges[epic.id].blocks) == 1100
      assert Enum.all?(kids, &(edges[&1.id].parent_id == epic.id))
    end
  end
end
