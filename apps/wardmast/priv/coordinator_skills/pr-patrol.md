---
name: pr-patrol
description: What PR patrol files, how to scope it to authors, and when config changes apply. Use when patrol files unexpected follow-up tickets or seems not to respond to config.
---
# PR patrol

PR patrol watches open PRs for unresolved review threads, a CHANGES_REQUESTED
review, or a settled failing **required** check, and auto-files a follow-up
ticket (plus an idle worker shell) so they do not go stale. Optional checks
and checks still in progress never fire it.

## First enablement sweeps the whole backlog

When coverage is newly enabled for a workspace, the first pass walks every
currently-open PR with unresolved threads. Expect a burst of follow-up tickets
and idle shells once, not a slow trickle. Warn the operator before enabling.

## Scope it to specific authors

`pr_patrol.author_logins` limits patrol to the listed authors' PRs; unset,
it patrols everyone's. Set it with `mcp__wardmast__workspace_config_set` (CLI:
`arb config set`), never a raw API PATCH.

## Config changes lag by up to one tick

Patrol re-reads workspace config fresh on every tick (default 60s). No restart
is needed, but a change can lag one cycle. If a scope change seems not to have
applied, wait for the next cycle before assuming something is broken.
