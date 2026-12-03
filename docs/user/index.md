# Wardmast user guide

Wardmast turns tickets into reviewed, merged code. You file a ticket, a
**worker** (an AI coding agent) does the work in its own git worktree, a
**review gate** checks the result, and the **merge queue** lands it. You watch
from a dashboard in your browser or the desktop app, or from the `ward`
command line.

This guide is for the person using Wardmast. If you are setting up an AI
**coordinator** session that drives Wardmast for you, run `ward init` — it
writes the coordinator's own documents (`AGENTS.md` and `docs/*.md`) into the
directory you give it. Those are not part of this guide.

## Pages

| Page | Read it to |
| --- | --- |
| [Install](install.md) | Put Wardmast on a Mac, a Linux desktop, or a Linux server |
| [First run](first-run.md) | Walk the setup wizard from an empty install to your first ticket |
| [Repos and trackers](repos-and-trackers.md) | Register git repos and connect GitHub, GitLab, Jira, Linear or Shortcut |
| [Providers and accounts](providers-and-accounts.md) | Sign in to Claude, Codex and other agent CLIs, and manage accounts and limits |
| [Running and reviewing work](running-and-reviewing.md) | Dispatch tickets, watch workers, read reviews, land merges |
| [Backup and key recovery](backup-and-key-recovery.md) | Back up the database and the encryption key, and recover from a loss |
| [Upgrade](upgrade.md) | Move to a new version, and roll back |
| [Troubleshooting](troubleshooting.md) | Diagnose a server that will not start, a worker that will not run, a CLI that cannot connect |

## The ideas in one minute

| Term | Meaning |
| --- | --- |
| **Workspace** | A group of repos, tickets and settings. Most people have one. |
| **Repo** | A git checkout on the machine that runs Wardmast. Workers get their own worktree of it; your checkout is not changed. |
| **Ticket** | A unit of work. States: Backlog, Blocked, Ready, In progress, Merging, Verifying, Closed. Only Ready tickets are started. |
| **Worker** | An agent run on a provider's CLI under your login. |
| **Provider / account** | The agent service (Claude, Codex, …) and the identity its quota and limits belong to. |
| **Review gate** | The automated review a worker's pull request must pass before it merges. |
| **Merge queue** | Lands approved pull requests, re-checking CI and conflicts. |

## Conventions

- `ward` is the command line. `ward help` prints every command, and every
  command accepts `--help`. Most accept `--json`.
- Dashboard page names (Board, Tickets, Workers, Providers, Settings, …) are
  the entries in the left-hand menu.
- The dashboard is at `http://127.0.0.1:4848` unless the desktop app chose
  another port (it opens the right one for you).
- Installs made before the product was renamed use older file and service names;
  the one-time migration is in [Upgrade](upgrade.md#installs-made-before-the-rename).

## Going deeper

The reference runbooks next to this guide go further than a first-time user
needs: [self-update](../self-update.md), [secrets at rest](../secrets-at-rest.md),
[Cloak key rotation](../cloak-key-rotation.md), [remote access](../remote-access.md),
[running on macOS](../running-on-macos.md), [the desktop shell](../desktop-shell.md),
[worker security](../worker-security.md) and [external trackers](../external-trackers.md).
