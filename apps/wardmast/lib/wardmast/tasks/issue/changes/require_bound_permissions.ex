defmodule Wardmast.Tasks.Issue.Changes.RequireBoundPermissions do
  @moduledoc """
  Refuses `:promote` and `:promote_to_ready` when a ticket in `:backlog`
  declares a required permission (`prod_read`, `prod_ssh`, `secrets:<name>`,
  `research_read`) that has no binding in its workspace's `guardrails.bindings`.

  An issue already past `:backlog` skips the check so `:promote_to_ready` stays
  idempotent.
  """

  use Ash.Resource.Change

  alias Ash.Changeset
  alias Wardmast.Guardrails.Permissions, as: Vocabulary
  alias Wardmast.Tasks.Permissions

  @impl true
  def change(changeset, _opts, _context) do
    Changeset.before_action(changeset, &check/1)
  end

  defp check(changeset) do
    issue = changeset.data
    permissions = issue.permissions || []

    if issue.state != :backlog or permissions == [] do
      changeset
    else
      block = Permissions.workspace_block(issue.workspace_id)

      case Vocabulary.unbound(permissions, block) do
        [] ->
          changeset

        unbound ->
          Changeset.add_error(changeset,
            field: :permissions,
            message:
              "Cannot promote #{issue.id} to Ready: #{Vocabulary.unbound_phrase(unbound)} " <>
                "(add the binding in guardrails.bindings or remove the permission)"
          )
      end
    end
  end
end
