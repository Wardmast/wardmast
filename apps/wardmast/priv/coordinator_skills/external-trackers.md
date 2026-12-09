---
name: external-trackers
description: Quirks of external trackers (GitHub, GitLab, Shortcut, Jira) - gated transitions, status_map mismatches, tracker_sync, link direction. Use when a tracker sync, create, or merge fails silently.
---
# External tracker quirks

## Gated transitions need worker-produced fields

Some trackers gate a status transition on custom fields, e.g. QA or deployment
notes required before Code Review. With those empty, the `pr_opened` sync fails
and escalates instead of silently skipping. The **worker** produces the notes
(`--qa-notes`, `--deployment-notes` on `ticket update`) before the transition
can succeed.

Some trackers also want rich-text fields in their structured document format
(Atlassian's ADF), even when the reported schema type says `string`. A plain
string can be silently rejected or mangled: check the accepted payload shape.

## A wrong `status_map` fails silently and permanently

An adapter's default `status_map` may not match the real board's workflow
states. Then `arb ticket create` succeeds locally but the upstream push fails,
and the create-to-tracker push fires only once, with no retry. The ticket ends
with `tracker_ref: null` and cannot sync status back. If you see that, do not
retry the same create:

1. Compare the adapter's default `status_map` with the real board's states
   (usually a workflow id or state-name mismatch).
2. Fix it: `arb config set tracker.config.status_map '{...}' -w <ws>`.
3. Close the broken local record and recreate it.

## `tracker_sync` is reconciliation, not a push

`mcp__wardmast__tracker_sync` (CLI: `arb ticket sync`) claims
assigned-but-untracked issues and closes orphaned ones. It does **not** push
field updates or force a transition. Use the tracker-specific update path for
that.

## Dependency link direction can be reversed

Inward/outward parameter names on a tracker's REST API for "X blocks Y" are
often counterintuitive. After creating a link, verify the direction in the
tracker UI instead of trusting the parameter names.

## Numeric vs string project identifiers

Some trackers accept `group/project` in the web UI but 404 on it through the
API, wanting the numeric project id. If an otherwise-correct call 404s, try
the numeric id.

## GitLab workspaces need both `host` and `project_id`

`merge.config` needs both set explicitly; `credentials_ref` alone is not
enough. Nothing fails at config-set or dispatch time. It surfaces after
ReviewGate approves, when the merge fails with
`{:merge_failed, %Wardmast.Mergers.Gitlab.Error{kind: :config_missing}}`,
leaving the run `failed`, `pr_ref: null`, and the ticket `in_progress` forever.

```
arb config set merge.config.host gitlab.com -w <ws>
arb config set merge.config.project_id <numeric-id> -w <ws>
```

Set them even if the values seem obvious or already in credentials.

## A code-evidence audit with no evidence is inconclusive

A ticket with no code or git evidence is not necessarily "not started": it may
track non-code work (ops, a manual migration, research, a decision). Treat
that result as "audit does not apply", flag those tickets separately, and
confirm with the operator before changing their status.

## Keep internal framing out of external comms

When posting to a coworker's PR, a Slack thread, or similar, do not leak
internal framing ("per the team lead", "my coordinator says"). Write in the
operator's own first-person voice, as one collaborator to another.
