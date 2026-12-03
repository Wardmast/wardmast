# First run

A new install with no workspace opens the **setup wizard** at `/welcome` (the
dashboard's front page sends you there). It has five steps, shown as tabs
across the top: **Workspace**, **Repo**, **Tracker**, **Provider**, **First
ticket**. Each step saves as you go, so you can leave and come back — progress
is read from what you already created, never from a separate copy, and
repeating a step reuses what exists instead of duplicating it. An install that
already has a workspace is never redirected here.

You can skip any step after the first with **Skip this step** (or **Next**
once a step is done), or leave the whole wizard with **Skip setup — I'll do it
myself**. Once you finish or skip, the wizard does not return on its own;
**Settings** has a link to reopen it, or browse to `/welcome`.

Before you start, [install](install.md) Wardmast and have one git repository
on this machine ready to try, with at least one agent CLI installed.

## 1. Workspace

A workspace groups your repos, tickets and settings. Either press **Use**
beside a workspace you already have, or fill in **Name** (for example
`my-project`) and **Ticket prefix** (short, goes in front of ticket ids; blank
uses `bd`), then **Create workspace**.

## 2. Repo

Type the **Path to the checkout** — a git repository on this machine — and
press **Check**. Wardmast shows the remote, the default branch and any
toolchain file it found (such as `.tool-versions`). Confirm or change the
**Name** (what tickets call this repo) and press **Add repo**. Workers get
their own worktree of it; your checkout is not changed. Registered repos are
listed with a check mark.

## 3. Tracker

Choose where tickets are mirrored: **None — Wardmast only**, or one of the
supported trackers (GitHub, GitLab, Jira, Linear, Shortcut). You can change
this later in the workspace settings. For a tracker, store its token as a
secret (write-only: it is encrypted and never shown again), pick it as the
credential and test the connection. Details and the device-flow sign-in are
in [Repos and trackers](repos-and-trackers.md).

## 4. Provider

Workers run on a provider's command-line tool under your own login. The step
lists the ones it knows with a badge: **Ready**, **Found**, **Needs upgrade**
or **Not installed**. For a missing or outdated one it shows the install or
upgrade command; run it in a terminal and press **Re-check**.

Pick a provider and press **Connect**. A panel shows the sign-in link and a
device code, plus a box for **Code from the sign-in page** if the provider
gives you one to paste back, and a live status. **Cancel** stops the attempt.
Connecting is only available from the machine the server runs on (a loopback
browser or the desktop app), not from a remote session. More in
[Providers and accounts](providers-and-accounts.md).

## 5. First ticket

File a small first ticket: **Title**, optional **Description**,
**Acceptance criteria** and, when you have several, the **Repo**. Press **File
ticket**. It lands in **Backlog** and nothing runs.

To start work, press **Move to Ready…**. Wardmast asks you to confirm because
a run uses your provider quota: **Yes — start a run and use quota**, or **Not
now**. A repeated title is refused and points at the existing ticket. Press
**Finish setup** when done.

Next: [watch the worker and review the result](running-and-reviewing.md).
