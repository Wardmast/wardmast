---
name: review-gate
description: ReviewGate edge cases - verdicts that look wrong but are not, and ones that look right but are wrong. Use when a review verdict, escalation, or missing PR surprises you.
---
# ReviewGate edge cases

ReviewGate is the pre-merge step: an implementer and a reviewer go back and
forth for a bounded number of rounds, then it merges or escalates to you.

## It cannot self-approve its own PRs

GitHub blocks a bot identity from approving its own PR. For a PR authored
under Wardmast's identity the reviewer posts a *comment* verdict and the
merge **parks waiting on a human teammate**. That is expected, not a bug. For
a coworker's PR a normal formal review is possible.

## Changes-requested looks like a failure but is a verdict

A review task that returns changes-requested shows status `failed`, reason
`:review_gate_rejected`. Read it as "the reviewer said no", not "something
broke".

## "Empty branch" / "no work" verdicts are usually wrong

Before trusting one, check two causes:

1. The implementer edited files but never ran `git commit`. `HEAD == base`, so
   the diff is empty to git although the files changed on disk.
2. The reviewer diffed a **stale HEAD**, looking before the latest commit landed.

Inspect the worktree yourself: `git status`, `git log <base>..HEAD`, and the
files. Verify the reviewer's diff, not only the implementer's claim.

## A gate-FAILED ticket can still have an open, mergeable PR

The work flow opens a PR whether or not the gate passed. Check `gh pr list`
for the ticket's branch before writing the work off. If a mergeable PR exists:
review it yourself, merge it, then close the ticket manually (close-on-merge
does not fire because the gate never passed).

## No PR is correct for research-only tickets

A `research` or `task` ticket closes with `pr_ref: nil` and **no verdict**.
That is a clean completion; read the ticket `notes` for the findings. The
reverse is a failure: a `bug`/`feature`/`chore` ticket that closes with no PR
and no diff is the empty-branch case above.

## A well-formed REQUEST_CHANGES can still be wrong

Look for the **PARTIAL-verification** banner. A reviewer that gave up
mid-verification may flush findings drafted earlier, restating a prior round
against code since fixed. It must disclose this with `VERIFICATION: PARTIAL`;
if a fully-verified re-prompt still comes back partial, the findings carry a
`ISSUED WITHOUT FULL VERIFICATION` banner. When you see it, check each cited
`file:line` against the current diff before acting, or telling the
implementer to "fix" something already fixed.

## Escalations after the round cap need judgment

Either the reviewer kept finding real issues, or the two sides talked past
each other. Read the full implementer-reviewer transcript before ruling. Do
not assume the worst because rounds ran, and do not rubber-stamp for the same
reason.
