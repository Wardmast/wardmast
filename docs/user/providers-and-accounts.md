# Providers and accounts

A **provider** is an agent service whose command-line tool runs your workers:
Claude, Codex, Antigravity (also written `gemini`) and Grok. A **provider
account** is the identity behind a login. Quota, concurrency limits and
credentials hang off the account, so they survive when you re-authenticate.

## Install and sign in

1. Install the provider's CLI. The [wizard's provider step](first-run.md) and
   the **Providers** page show which are missing and the exact command.
2. Sign in. In the dashboard, **Providers** → the account → **Log in** (or
   **Re-authenticate**). A panel shows the sign-in link and device code, a
   paste box for a returned code, the live state and **Cancel**. The panel
   offers a **Show terminal** fallback. Logging in is limited to the machine the
   server runs on: a browser on loopback, or the desktop app.
3. Check:

   ```sh
   ward account list
   ward server doctor --all      # the "auth & providers" group
   ```

The credential is stored encrypted at rest. It is never displayed again and
never written to logs.

## Accounts

Each **Providers** card shows the provider, the account name, attached
workspaces, quota pools against their pace, the concurrency ceiling, credential
health and the last 30 days of usage and cost. From a card you can create an
account, add or rotate a credential, and attach or detach a workspace.

```sh
ward account list [--provider claude]
ward account show claude:default
ward account create claude work --label "Work" --max-concurrent 2
ward account set claude:work --max-concurrent 3 --disable
```

`--help` on `ward account` lists every limit (throttle thresholds, daily
burn cap, spend cap and window, and more).

## Limits and pausing

- **Per machine:** how many workers a machine runs (`ward node set`).
- **Per account:** `--max-concurrent`.
- **Per repo:** `worker.repos.<repo>.max_concurrent` in config.
- **Pause** a provider or one account — it drops out of all routing. Running
  workers keep going unless you add `--stop-running`:

  ```sh
  ward provider pause claude --reason "weekly limit"
  ward provider list
  ward provider resume claude
  ```

- **Quota** use is on the dashboard's **Usage** page and `ward quota`,
  `ward usage`.

## Where credentials live

Dashboard-entered secrets are encrypted with the install's encryption key; if
you lose that key they cannot be read again — see
[Backup and key recovery](backup-and-key-recovery.md). To hold them in a cloud
secret manager instead, see [secrets at rest](../secrets-at-rest.md).
