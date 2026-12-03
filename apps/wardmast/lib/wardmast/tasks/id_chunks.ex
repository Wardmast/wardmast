defmodule Wardmast.Tasks.IdChunks do
  @moduledoc """
  Run an id-set query in bounded chunks.

  SQLite refuses an expression tree deeper than 1,000 ("Expression tree is too
  large"), and Ash compiles `id in ^ids` (and `Ash.Query.load/2` of a
  relationship over many rows) into one `id = ? OR id = ? …` chain. Any list
  read that filters by the ids of an unbounded set goes through `flat_map/3`
  instead, so no single query carries more than `chunk` terms per id list
  (bd-cnqr2e, bd-a1ar6n).
  """

  @default_chunk 200

  @doc """
  Apply `fun` to each chunk of the unique `ids` and concatenate the results.
  `fun` must return a list. A filter that uses the chunk in two `in` terms
  (`from in ^c or to in ^c`) stays well under the limit at the default size.
  """
  @spec flat_map([term()], pos_integer(), ([term()] -> [term()])) :: [term()]
  def flat_map(ids, chunk \\ @default_chunk, fun) when is_function(fun, 1) do
    ids |> Enum.uniq() |> Enum.chunk_every(chunk) |> Enum.flat_map(fun)
  end
end
