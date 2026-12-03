defmodule Wardmast.Tasks.Issue.Calcs do
  @moduledoc """
  Batch calculations for the parent-with-progress rollup.

  A task is a *parent* of every task it points at with a `:parent_of`
  dependency edge (`from_issue` is the parent, `to_issue` the child — see
  `Wardmast.Tasks.Dependency`). These calculations roll the children up into a
  `{closed, total}` progress pair on the parent:

    * `child_total`  — count of `:parent_of` children
    * `child_closed` — count of those children whose state is `:closed`

  Callers compose a "progress" map: `%{closed: child_closed, total: child_total}`.

  This replaces the old `Convoy`/`ConvoyMembership` aggregates: a tracked
  grouping is now just a normal task with `:parent_of` children. Like the old
  Convoy calcs, these are module calculations rather than inline aggregates —
  SQLite (ash_sqlite 0.2.x) does not support inline aggregates across the
  dependency join — so they batch across every parent in the load to avoid an
  N+1 over `Ash.read!`.
  """

  require Ash.Query

  defmodule ChildTotal do
    @moduledoc false
    use Ash.Resource.Calculation

    def calculate(issues, _opts, _context) do
      require Ash.Query
      parent_of = :parent_of
      ids = Enum.map(issues, & &1.id)

      edges =
        Wardmast.Tasks.IdChunks.flat_map(ids, fn chunk ->
          Wardmast.Tasks.Dependency
          |> Ash.Query.filter(type == ^parent_of and from_issue_id in ^chunk)
          |> Ash.read!()
        end)

      counts = Enum.frequencies_by(edges, & &1.from_issue_id)
      {:ok, Enum.map(issues, fn i -> Map.get(counts, i.id, 0) end)}
    end
  end

  defmodule ChildClosed do
    @moduledoc false
    use Ash.Resource.Calculation

    def calculate(issues, _opts, _context) do
      require Ash.Query
      parent_of = :parent_of
      ids = Enum.map(issues, & &1.id)

      edges =
        Wardmast.Tasks.IdChunks.flat_map(ids, fn chunk ->
          Wardmast.Tasks.Dependency
          |> Ash.Query.filter(type == ^parent_of and from_issue_id in ^chunk)
          |> Ash.read!()
        end)

      # Not `Ash.Query.load(:to_issue)`: that is one `id = ? OR …` chain over
      # every child edge (bd-cnqr2e).
      closed =
        edges
        |> Enum.map(& &1.to_issue_id)
        |> Wardmast.Tasks.IdChunks.flat_map(fn chunk ->
          Wardmast.Tasks.Issue
          |> Ash.Query.filter(id in ^chunk and state == :closed)
          |> Ash.Query.select([:id])
          |> Ash.read!()
        end)
        |> MapSet.new(& &1.id)

      closed_counts =
        edges
        |> Enum.filter(&MapSet.member?(closed, &1.to_issue_id))
        |> Enum.frequencies_by(& &1.from_issue_id)

      {:ok, Enum.map(issues, fn i -> Map.get(closed_counts, i.id, 0) end)}
    end
  end
end
