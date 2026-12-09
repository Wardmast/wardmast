---
name: triage-and-file
description: Filing conventions for new tickets - priority, difficulty, and issue_type. Use before creating or dispatching any ticket.
---
# Triage and file

Get the ticket right before you file or dispatch it. A worker's setup is
decided once, from the ticket as it stood at dispatch time.

## Two orthogonal axes

- `--priority 0..4` (P0..P4): how **urgent**. Drives scheduling order.
- `--difficulty 0..5` (D0..D5): how **hard**. Drives the model and thinking
  budget routed to the worker.

A P0 can be a one-line config bump (D0); a P3 can be a hard refactor (D3).
Do not conflate them.

Rate difficulty as the MAX over: scope (files/modules touched), design
uncertainty, reasoning depth (mechanical vs concurrency/correctness), blast
radius, breadth of context required.

```
D0 Trivial  - single-file, fully specified, no judgment
              (typo, rename, config bump, doc edit).
D1 Simple   - localized, clear approach, light reasoning.
D2 Moderate - multi-file or some design choice (default if omitted).
D3 Hard     - cross-cutting, non-obvious design, correctness-critical.
D4 Extreme  - novel architecture, deep ambiguity, may warrant multi-pass.
D5 Flagship - a deliberate escalation, set by the operator by hand. Never an
              ordinary rating: reach for it only when D4 has already failed.
```

Put a one-line **difficulty justification** in the description ("D3 because
the change spans the dispatcher, two adapter configs, and the review seam")
so a reviewer can sanity-check the call.

## `issue_type` says whether a PR is expected

- `bug` / `feature` / `chore`: the worker changes code, commits, and opens a
  PR. ReviewGate engages on that PR before merge.
- `research`: no PR. Output is findings (tracing a bug, a spike). The worker
  reports through `ticket_update_progress` notes and closes with no diff.
- `task`: no PR. A plain operational action (a restart, a config flip) closed
  with a short outcome note.
- `decision`: a choice to make and document, not implement.
- `epic`: groups children via `parent_of` edges; never worked directly.

Never file code work as `research` or `task`: both skip the commit gate and
ReviewGate. Never file a pure investigation as `bug`: a worker that
correctly produces no diff dead-ends waiting on a review with nothing to
review.

## Get it right before dispatch

Worktree provisioning is decided once, from `issue_type` at dispatch time.
Fixing the type afterwards with `ticket_update` does **not** exempt an
already-dispatched worker from the commit gate. If you catch the mistake
early, stop the worker and re-dispatch fresh.
