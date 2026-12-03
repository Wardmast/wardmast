# Running and reviewing work

## The life of a ticket

```
Backlog → Ready → In progress → Merging → Verifying → Closed
              ↘ Blocked (waiting on other tickets)
```

- **Backlog** — filed, not started. Nothing runs here.
- **Ready** — cleared to start. The scheduler (autopilot) dispatches Ready
  tickets in priority order, within your concurrency limits.
- **In progress** — a worker is implementing it in its own worktree and branch.
- **Merging** — the pull request is open; the review gate and the merge queue
  take it from here.
- **Verifying** — merged; waiting for someone to confirm it works.
- **Closed** — done.

The **Board** (the dashboard's front page) shows every ticket in these
columns, with the reason a Ready ticket is waiting.

## File and start a ticket

```sh
ward ticket create "Fix the typo in the README" --repo my-project \
  --acceptance "README says 'receive'"
ward ticket promote <id>          # Backlog → Ready (or Blocked, if it has dependencies)
```

Or use **Tickets** → new ticket in the dashboard. Promoting needs acceptance
criteria, because the reviewer judges the work against them. Once a ticket is
Ready the autopilot starts it. To start one right now, or on a chosen repo
or provider:

```sh
ward dispatch <id> my-project --provider claude
```

A run uses provider quota. To stop the autopilot starting anything new:

```sh
ward scheduler pause
ward scheduler status      # running / draining / quiescent
ward scheduler resume
```

## Watch a worker

- **Workers** shows live runs and **Run history** shows past ones. Open a
  worker for its output as it arrives.
- **Sessions** lists interactive terminals.
- From a terminal:

  ```sh
  ward worker list
  ward worker show <ticket-id>      # current run and recent runs
  ward worker log <ticket-id>       # the full transcript
  ward worker stop <ticket-id>
  ward worker resume <ticket-id>    # continue the previous session in the same worktree
  ```

If a worker needs you, the ticket is parked and a message appears in the
coordinator mailbox. `ward attention` lists what needs a human;
`ward message inbox` reads and clears the mailbox.

## Review

When a worker finishes, its pull request goes to the **review gate**: a
review worker reads the diff against the ticket's acceptance criteria and
either approves or asks for changes, which sends a fix pass back to the
implementer. Rounds repeat until it passes or the gate escalates to you.

- **Reviews** lists review records with their verdicts.
- **Merge queue** shows what is waiting to land and why.

```sh
ward review list
ward review show <review-id>
ward review rounds <ticket-id>
```

When the gate escalates, you rule on it:

```sh
ward ticket resolve <id> --accept-as-is "<why>"     # land it as is
ward ticket resolve <id> --send-back "<why>"        # another fix pass
ward ticket resolve <id> --reject "<why>"
```

(`--amend "<reasoning>"` is the fourth form; see `ward ticket --help`.)

To review a pull request Wardmast did not open — a colleague's — use
`ward review --pr <url|number|owner/repo#N>`. Add `--report-only` to post
nothing, read the proposed comments with `ward review show`, and post the
ones you approve with `ward review greenlight`.

## Merging

The merge queue lands approved pull requests once CI is green and the branch
is current. If CI fails or there is a conflict, a fix pass is dispatched
automatically a bounded number of times, then the ticket parks for you.
`ward queue rerun-ci <id>` retries CI; `ward queue retry-auto-resolve <id>`
gives a parked ticket another automatic attempt.

After a merge the ticket moves to **Verifying**; confirm with
`ward ticket verify <id> --observed "<what you saw>"` (or `--failed "…"`).

## Keeping an eye on cost

**Usage** shows spend and quota by provider and account. **Providers** shows
each account's pace. Pause a provider with `ward provider pause` if you are
running short ([Providers and accounts](providers-and-accounts.md)).
