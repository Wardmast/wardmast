# Repos and trackers

## Repos

A repo is a git checkout on the machine running Wardmast, registered by name
in a workspace. Workers do their work in separate git worktrees created from
it, so your own checkout and branch are left alone.

**Add one:** in the dashboard open **Workspaces**, choose the workspace, and
use its repo section; or use the [first-run wizard](first-run.md). From the
command line:

```sh
ward config set repo_paths.my-project.path /path/to/my-project
ward repo list           # name, source and path of each registered repo
ward repo show my-project
```

A repo name with a dot in it is written with a backslash before the dot:
`'repo_paths.my\.repo.path'`.

Tickets name the repo they belong to (`ward ticket create "Fix typo" --repo
my-project`; in the dashboard, the **Repo** field). With one repo registered
that is filled in for you.

**Standing orders** are standing instructions given to every worker, for the
workspace or for one repo:

```sh
ward workspace standing-order add "Run the linter before finishing"
ward workspace standing-order add "Use the staging database" --repo my-project
ward workspace standing-order ls
```

**Merge behaviour** is workspace config. `ward config overview` summarises it;
`ward config schema` lists every key with its allowed values and defaults;
`ward config get`, `set` and `unset` read and change single keys (`set` merges
into the existing config, so sibling keys are kept).

## Trackers

A workspace can mirror its tickets to a tracker you already use. The choices
are **GitHub**, **GitLab**, **Jira**, **Linear**, **Shortcut**, or **none**
(tickets live in Wardmast alone).

Set it in the dashboard at **Workspaces** → the workspace → **Tracker**, or in
the wizard's tracker step.

### Credentials

Tracker tokens are stored in the workspace's encrypted secret vault, never in
plain config:

- **Secrets** pane → **Set secret**: a key name and the token. The value is
  write-only; afterwards only the key name is shown. **Replace** overwrites it.
- **Tracker** pane → **Credentials**: pick `secret:<key>`.

The same from a terminal:

```sh
ward workspace secret set github_token <token>
ward workspace secret ls                      # names only
ward config set tracker.config.credentials_ref secret:github_token
```

For GitHub and GitLab you can instead press **Authorize** on the Tracker pane
to sign in with a one-time code and URL (the device flow). It needs an OAuth
app's client ID; see [external trackers](../external-trackers.md) for how to
register one.

Press **Test connection** to check the saved or unsaved values; it reports
`Connected as <identity>` or the tracker's own error. Testing never saves.

Everything specific to each tracker — field mapping, GitHub Apps, parent and
child ticket policy — is in [external trackers](../external-trackers.md).
To keep tokens out of Wardmast's own files, see
[secrets at rest](../secrets-at-rest.md).

### Pull existing issues in

```sh
ward ticket claim 123             # take upstream issue #123 as a Wardmast ticket
ward ticket sync                  # refresh from the tracker (add --dry to preview)
```
