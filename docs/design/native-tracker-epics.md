# Native Tracker Epics and Parent-Child Mirroring: Design

**Task:** `bd-8d85dd` (chore, GitHub #1696) · **Status:** Proposed (2026-12-02) · **Scope:** Design only (no code implementation)

**Problem statement:** When a Wardmast ticket with `issue_type: :epic` is mirrored outbound—or when `:parent_of` children exist under it—Wardmast creates an ordinary issue/story (e.g., Shortcut `sc-1409` *"Epic: multiple clinics (locations) within one organization"*, mirrored by `emr-8dkbas`) and leaves children unlinked upstream. Meanwhile, Wardmast already reads Shortcut Epics and GitHub Milestones inbound (`epic_for/1`) and tracks local parent/child hierarchy via `:parent_of` edges (`auto_close`, rollups, epic priority floors).

This document provides:
1. A per-tracker inventory across all six adapters in `apps/wardmast/lib/wardmast/trackers/` (`Shortcut`, `GitHub`, `Gitlab`, `Jira`, `Linear`, `None`), citing current implementation lines and upstream API / plan limits.
2. Outbound, inbound, re-parenting, and state-sync mappings per tracker, including explicit fallbacks where a tier lacks native epics (notably GitLab Free).
3. A dry-run-first migration plan (covering `sc-1409` / `emr-8dkbas` and all workspaces) with old-story disposition and full rollback.
4. Cross-cutting interactions (`tracker_sync`, `TrackerResync`, `task_sync_upstream_close`, `tracker_context_ref`, `Dedup`, `issue_type` derivation, and `"epic-<id>"` refs).
5. Prioritized proposed implementation tickets, Shortcut first.

---

## Summary of Current Architectural Gaps

Before looking at individual adapters, four shared seams explain why epics currently degrade to plain stories:

1. **`CreateUpstream.build_attrs/1` drops `:issue_type`, `:priority`, and parent info** (`apps/wardmast/lib/wardmast/tasks/issue/changes/create_upstream.ex:152-157`). Even though `Tracker.create_attrs` (`apps/wardmast/lib/wardmast/trackers/tracker.ex:129-135`) documents `:priority` and `:issue_type`, `CreateUpstream` only passes `:title`, `:description`, and `:status` into `Trackers.create_for_workspace/3`.
2. **`Wardmast.Trackers.Tracker` has no parent-linking or kind-routing callbacks** (`apps/wardmast/lib/wardmast/trackers/tracker.ex:169-476`). There is no `link_parent/2`, `unlink_parent/2`, or `list_children/1`, and `create/1` has no `:parent_ref` field.
3. **`Dependencies.add/4` and `remove/3` have no upstream sync hook** (`apps/wardmast/lib/wardmast/tasks/dependencies.ex:105-166`). Writing or removing a `:parent_of` edge updates SQLite and `maybe_auto_close/1` locally, never the tracker.
4. **Inbound epic mirroring forces `tracker_type: :none`** (`apps/wardmast/lib/wardmast/tasks/claim.ex:672-699`). `Claim.find_or_create_epic/2` sets `tracker_type: :none, tracker_ref: "epic-<id>"` specifically because closing the local epic would otherwise attempt to transition `"epic-<id>"` as if it were a story.

---

## 1. Per-Tracker Inventory

All six registered tracker adapters in `Wardmast.Extensions.Core` (`apps/wardmast/lib/wardmast/extensions/core.ex:23-28`) are inventoried below.

### 1.1 Shortcut (`apps/wardmast/lib/wardmast/trackers/shortcut.ex`)

* **Current behaviour (`file:line`):**
  * **Outbound create (`shortcut.ex:246-273`, `301-309`):** `create/1` unconditionally POSTs `/stories` with `%{"name" => title, "workflow_state_id" => state_id}` and optional `"description"`. It ignores `:issue_type`, `:priority`, and any parent epic—so an `:epic` ticket becomes an ordinary story, and child stories never receive `"epic_id"`.
  * **Ref routing (`shortcut.ex:75-80`, `118-217`, `438-470`, `697-758`):** `fetch/1`, `transition/2`, `update_fields/2`, `add_comment/2`, `add_remote_link/3`, `check_prior_claim/1`, `signal_claim/3`, `link_for/1`, and `parse_ref/1` all hardcode `/stories/#{ref}` or `/story/#{ref}`. Passing `"epic-1409"` fails or 404s.
  * **Inbound epic reads (`shortcut.ex:359-373`, `510-522`):** `search_stories({:epic, epic_id})` calls `GET /epics/#{epic_id}/stories`; `epic_for/1` reads `story["epic_id"]`, calls `GET /epics/#{epic_id}`, and returns `%{ref: "epic-#{epic_id}", title: ..., description: ...}`.
  * **Type & status derivation (`shortcut.ex:497-500`, `618-621`):** `extract_issue_type/1` maps `"story_type"` (`"bug"`, `"feature"`, `"chore"`) only—never `:epic`. `issue_status/1` checks `"archived"`, `"completed"`, `"started"`—fields that Shortcut Epics also carry.
* **Native construct:**
  * **Shortcut Epics** (`/api/v3/epics`) and story `"epic_id"` field ([Shortcut API v3 Docs](https://developer.shortcut.com/api/rest/v3)).
  * **Create Epic:** `POST /api/v3/epics` with `name` (required), `description`, `epic_state_id` (integer ID from `GET /api/v3/epic-workflow`), `owner_ids`, `label_ids`, `planned_start_date`, `deadline`. Returns `%{"id" => integer, "app_url" => ..., ...}`.
  * **Read/Update Epic:** `GET /api/v3/epics/{epic-public-id}` and `PUT /api/v3/epics/{epic-public-id}` (`name`, `description`, `epic_state_id`, `archived`, `owner_ids`, `completed_at_override`).
  * **Epic Workflow States:** `GET /api/v3/epic-workflow` returns the workspace's epic workflow states with `id`, `name`, `type` (`"unstarted" | "started" | "done"`), and `position`—directly analogous to `GET /api/v3/workflows` (`shortcut.ex:762-792`). Legacy string `"state"` is deprecated when `epic_state_id` is used.
  * **Epic Comments:** `GET /api/v3/epics/{id}/comments` and `POST /api/v3/epics/{id}/comments` (`%{"text" => body}`). Note: Epics do **not** support the Story `"external_links"` array (`add_remote_link/3` on an epic must post a comment or return `{:error, :not_supported}`).
  * **Child linking:** `POST /api/v3/stories` and `PUT /api/v3/stories/{id}` accept `"epic_id": <integer | null>`. Batch re-parenting uses `PUT /api/v3/stories/bulk` with `"story_ids"` and `"epic_id"`.
* **API limits & plan requirements:**
  * Epics and the `/epics` API are included on **all Shortcut plans** (Free, Team, Business, Enterprise); no higher-tier paywall blocks native Epics.
  * **Rate limit:** **200 requests per minute** per API token across v3 endpoints; exceeding returns `HTTP 429 Too Many Requests`.

### 1.2 GitHub (`apps/wardmast/lib/wardmast/trackers/github.ex`)

* **Current behaviour (`file:line`):**
  * **Outbound create (`github.ex:243-268`, `288-347`):** `create/1` POSTs `/repos/:owner/:repo/issues` with `"title"`, `"body"`, and `"labels"` (status label, `"priority: N"`, `"type: T"`). Because `CreateUpstream.build_attrs/1` omits `:issue_type`, `"type: epic"` is not written when creating an `:epic` ticket from `Issue.create`.
  * **Inbound type & grouping (`github.ex:439-499`):** `extract_issue_type/1` already maps `"type: epic"` and bare `"epic"` labels to `:epic` (`github.ex:446`). `epic_for/1` (`github.ex:458-463`) inspects `"milestone"` (`%{"number" => n, "title" => title}`) and returns `%{ref: "milestone-#{n}", ...}` (read-only; no `create` or `transition` exists for milestones).
  * **Children:** `parent_of` edges are never pushed to GitHub (no sub-issues, no milestone assignment, no tracking issue references).
* **Native construct candidates:**
  1. **GitHub Sub-issues + Native Issue Types (Primary recommendation):**
     * **Sub-issues REST API** ([GitHub REST API: Sub-issues](https://docs.github.com/en/rest/issues/sub-issues)):
       * `POST /repos/{owner}/{repo}/issues/{parent_number}/sub_issues` with `{"sub_issue_id": integer_db_id, "replace_parent": true}` (note: `sub_issue_id` is the issue's **internal database `.id` integer**, NOT `number`; passing `number` returns `422 Unprocessable Entity`).
       * `DELETE /repos/{owner}/{repo}/issues/{parent_number}/sub_issue` with `{"sub_issue_id": integer_db_id}`.
       * `GET /repos/{owner}/{repo}/issues/{number}/sub_issues` (list children) and `GET /repos/{owner}/{repo}/issues/{number}/parent` (get parent).
     * **Issue Types REST API** ([GitHub REST API: Issue Types](https://docs.github.com/en/rest/orgs/issue-types)): `GET /repos/{owner}/{repo}/issue-types` (also `GET /orgs/{org}/issue-types`, `GET /user/issue-types`); `"type"` field on issue create/patch when the repo/org defines an `"Epic"` issue type, with `"type: epic"` label fallback when not defined.
  2. **Milestones:** `/repos/{owner}/{repo}/milestones` (`POST`, `PATCH`, `milestone: integer` on issue create/patch). Milestones model time-boxed release targets rather than scoped epics (no assignees, no comment threads, no nesting, cannot represent sub-epics). Keep read-only support in `epic_for/1` as fallback only.
  3. **Markdown tasklist / tracking issues:** Superseded by GitHub's native Sub-issues API.
* **API limits & plan requirements:**
  * **Plan availability:** Sub-issues and Issue Types are available on **GitHub Free, Team, and Enterprise** (both organization and personal repositories).
  * **Hierarchy limits:** Max **100 direct sub-issues per parent**; max **8 levels of nesting**; **single parent per issue** (`"replace_parent": true` moves an issue from an old parent).
  * **Rate limits & App permissions:** Primary limit **5,000 requests/hour** (PAT or GitHub App installation; **15,000 req/hr** for GHEC org Apps) plus secondary mutation rate limits (`403`/`429`, already tracked by `Provider` / `github/error.ex`). GitHub App installations (`docs/external-trackers.md:62-64`, `apps/wardmast/lib/wardmast/trackers/github/config.ex:64`) already hold `issues: write`, which covers sub-issue mutations and setting `"type"` on issues; creating new org-level issue types requires org admin permissions (so Wardmast should *read* available issue types and fall back to `"type: epic"` label rather than requiring org admin scopes).

### 1.3 GitLab (`apps/wardmast/lib/wardmast/trackers/gitlab.ex`)

* **Current behaviour (`file:line`):**
  * **Outbound create (`gitlab.ex:229-255`, `508-561`):** `create/1` POSTs `/projects/:id/issues` with `"title"`, `"description"`, and comma-joined `"labels"` (`status`, `"priority: N"`, `"type: T"`). Again, `CreateUpstream` omits `:issue_type`, so `"type: epic"` is never sent.
  * **Inbound & children:** `Gitlab` does **not** implement `extract_issue_type/1` or `epic_for/1` (`gitlab.ex` has neither callback), and never reads or writes parent/epic links.
* **Native construct candidates:**
  1. **GitLab Group Epics via Work Items GraphQL API (Primary on Premium/Ultimate):**
     * **Important deprecation:** The legacy Epics REST API (`/api/v4/groups/:id/epics`, Epic Issues, Epic Links) was **deprecated in GitLab 17.0** and frozen in favor of the **Work Items GraphQL API** (Epics migrated to Work Items, GA in GitLab 18.1) ([GitLab Work Items API](https://docs.gitlab.com/ee/api/graphql/reference/#workitem)).
     * Mutations: `workItemCreate` (with `workItemTypeId` for Epic in the group namespace `fullPath`), `workItemUpdate` (`hierarchyWidget: { parentId: gid }` or `workItemHierarchyAddChildrenItems`), using Global IDs (`gid://gitlab/WorkItem/<id>`).
     * Requires a **group namespace** (`group_id` / parent group of `project_id`), because Epics in GitLab are group-level objects, not project-level.
  2. **Project-level Parent Issue + Task Work Items or Issue Links (Free tier fallback):**
     * On **GitLab Free**, Group Epics are unavailable (`403 Forbidden`).
     * GitLab Free supports:
       * **Project Issues + `Task` Work Items** (1 level: `Issue` → `Task` via GraphQL `workItemCreate`/`hierarchyWidget`) — works for an epic mapped to a Project Issue if children are Tasks, *or*
       * **Project Issues (`"type: epic"` label) + Issue Links** (`POST /projects/:id/issues/:iid/links` with `link_type: "relates_to"` or `"blocks"`), *or*
       * **Project Milestones** (`/projects/:id/milestones`, Free tier).
* **API limits & plan requirements:**
  * **Plan requirements (critical constraint):**
    * **GitLab Free:** No Group Epics (`403 Forbidden`). Supports project-level Issues, Tasks (1-level under Issue), Issue Links, and Milestones.
    * **GitLab Premium:** Group-level Epics (single-level Epic → Issue).
    * **GitLab Ultimate:** Multi-level nested Epics (Epic → Child Epic → Issue → Task).
  * **API limits (GitLab.com):**
    * Free: **5,000 req/hr**, **100 req/min** burst.
    * Premium: **15,000 req/hr**, **1,250 req/min** burst.
    * Ultimate: **25,000 req/hr**, **2,000 req/min** burst.
    * `workItemHierarchyAddChildrenItems` / `hierarchyWidget` caps batch child additions (50–1,000 per request depending on instance configuration).

### 1.4 Jira (`apps/wardmast/lib/wardmast/trackers/jira.ex`)

* **Current behaviour (`file:line`):**
  * **Outbound create (`jira.ex:368-396`, `1250-1266`):** `create/1` POSTs `/issue` with `"project" => %{"key" => cfg.project_key}`, `"issuetype" => %{"name" => issue_type}` defaulting to `@default_issue_type` (`"Task"`), and `translate_fields(cfg, domain_fields)`. Because `CreateUpstream.build_attrs/1` omits `:issue_type`, every local `:epic` is created in Jira as a `"Task"`.
  * **Inbound & children:** `Jira` does **not** implement `extract_issue_type/1` or `epic_for/1`, and `build_create_payload/3` / `update_fields/2` never read or write `fields.parent`.
* **Native construct:**
  * **Jira `Epic` issue type + unified `fields.parent`:**
    * Create epic via `POST /rest/api/3/issue` with `"issuetype" => %{"name" => "Epic"}` (configurable via `issue_type_map` in `Jira.Config` for localized/custom Jira schemes, e.g., `"Epic"` vs `"Initiative"`).
    * Link child on create/update via `"fields" => %{"parent" => %{"key" => epic_key}}` (`PUT /rest/api/3/issue/{child_key}`; pass `"parent" => nil` to unlink).
    * **Deprecation note:** Atlassian removed legacy `"Parent Link"` on **June 13, 2025** and legacy `"Epic Link"` (`customfield_10014`) on **September 13, 2025** ([Atlassian Deprecation Notice](https://developer.atlassian.com/cloud/jira/platform/deprecation-notice-parent-and-epic-link/)). `fields.parent` is now the single unified field across both company-managed and team-managed Jira Cloud projects.
    * List children via JQL `POST /rest/api/3/search/jql` (`parent = "KEY"`).
* **API limits & plan requirements:**
  * **Plan availability:** `Epic -> Standard Issue (Story/Task/Bug) -> Sub-task` is available on **all Jira Cloud plans (Free, Standard, Premium, Enterprise)**. Only hierarchy levels *above* Epic (e.g., Initiative) require **Jira Premium / Enterprise (Advanced Roadmaps)**.
  * **Rate limits:** Atlassian Cloud uses a points-based quota system per app/user pool returning `HTTP 429` with `Retry-After`; unbounded JQL searches are rejected (queries must scope by project/parent).
  * **Workflow caveat:** Jira workflows—and therefore status names, transitions, and gating screen/validator fields (`jira/config.ex:90-195`)—can differ for `"Epic"` vs `"Story"`/`"Task"`. `Jira.Config` already handles per-type destination matching (`execute_path/3`, `jira.ex:1042-1064`), but workspaces whose Epics use a distinct status set may need an optional `epic_status_map` fallback.

### 1.5 Linear (`apps/wardmast/lib/wardmast/trackers/linear.ex`)

* **Current behaviour (`file:line`):**
  * **Outbound create (`linear.ex:321-355`, `691-706`):** `create/1` calls `issueCreate` with `teamId`, `title`, `description`, `priority`, and `stateId`. It ignores `:issue_type` and any parent.
  * **Inbound & children:** `Linear` does **not** implement `extract_issue_type/1` or `epic_for/1`; `issue_query/0` (`linear.ex:770-805`) does not fetch `parent`, `project`, or `labels`.
* **Native construct candidates:**
  1. **Parent Issue (`parentId`) + optional `"Epic"` label (Primary recommendation):**
     * Linear has no separate `Epic` table—its native issue hierarchy uses `parentId` on `IssueCreateInput` / `IssueUpdateInput` (`issueCreate`, `issueUpdate`), accepting either the parent issue's UUID or identifier (`ENG-123`) ([Linear GraphQL API](https://developers.linear.app/docs/graphql/working-with-the-graphql-api)).
     * Child issues share the same `ENG-N` identifier space, comment threads, workflow states, and `Sync` transitions, and support `subIssueSortOrder`. If `projectId` is omitted on a sub-issue, Linear automatically inherits the parent's project (when the project includes the team).
  2. **Linear Projects (`projectCreate` / `projectUpdate` / `projectId`):**
     * Projects are cross-team initiative containers with their own `ProjectStatus` (`backlog | planned | started | paused | completed | canceled`), `targetDate`, `leadId`, and `milestones`—a different state machine from team workflow `stateId`.
     * Best supported as an **opt-in workspace mode** (`"epic_mode": "project"`, using `"project-<uuid>"` refs) for operators who organize Wardmast epics as Linear Projects rather than parent issues.
* **API limits & plan requirements:**
  * **Plan availability:** Sub-issues (`parentId`) and Projects (`projectCreate`) are available on **all Linear plans** (Free, Basic, Business, Enterprise).
  * **Rate limits:** Dual leaky-bucket limits over a 1-hour window:
    * **Personal API keys:** **2,500 requests/hr** and **3,000,000 complexity points/hr** (OAuth apps: **5,000 req/hr** and **2,000,000 pts/hr**).
    * **Single-query cap:** **10,000 complexity points max** per GraphQL query (`0.1`/field, `1`/object, multiplied by connection `first`, defaulting to `50`). Nested `children` queries multiply exponentially and will trip the 10,000-pt cap; queries for an epic's children **must be flattened** using `issues(filter: { parent: { id: { eq: $id } } }, first: 100)`.
    * **Plan multipliers:** Free/Basic `1×`, Business `2×`, Enterprise `5×`. Exceeding returns `HTTP 429`.

### 1.6 None (`apps/wardmast/lib/wardmast/trackers/none.ex`)

* **Current behaviour (`none.ex:20-60`):** All callbacks are no-ops or return `{:error, :not_supported}`.
* **Native construct:** None. Wardmast's local `:parent_of` edges and `auto_close: true` remain the sole representation.

---

## 2. Mapping Design

### 2.1 Shared Behaviour & Core Seams

Add the following to `Wardmast.Trackers.Tracker` (`apps/wardmast/lib/wardmast/trackers/tracker.ex`) and `Wardmast.Trackers` (`apps/wardmast/lib/wardmast/trackers.ex`):

1. **Extend `create_attrs`** (`tracker.ex:129-135`):
   * Keep `:issue_type` (`"epic"` / `:epic`, etc.) and `:priority` (`0..4`), and add optional `:parent_ref` (`Tracker.ref() | nil`).
   * Update `CreateUpstream.build_attrs/1` (`create_upstream.ex:152-157`) to populate `:issue_type`, `:priority`, and `:parent_ref` (resolved from the ticket's existing `:parent_of` parent's `tracker_ref`, if non-blank—safe because `Create` and `BatchCreate` commit the `:parent_of` edge inside the transaction *before* calling `CreateUpstream.mirror/1` at `create.ex:193-210` and `batch_create.ex:566-575`).
   * In `BatchCreate.finish/3` (`batch_create.ex:566-588`), sort `entries` topologically by `:parent_of` (parents before children) before calling `CreateUpstream.mirror/1`, so a batch creating an epic + children in one call mints the native epic first and passes its `"epic-<id>"` / key as `:parent_ref` to each child!
2. **New optional callbacks on `Tracker`:**
   * `@callback link_parent(child_ref :: ref(), parent_ref :: ref()) :: :ok | {:error, term()}`
   * `@callback unlink_parent(child_ref :: ref(), parent_ref :: ref()) :: :ok | {:error, term()}`
   * Note: `search_stories({:epic, epic_ref})` (`tracker.ex:411`) already exists; standardize it to accept either bare ID (`"1409"`) or prefixed epic ref (`"epic-1409"`).
3. **Re-parenting hook in `Dependencies`:**
   * In `Dependencies.add/4` and `remove/3` (`dependencies.ex:105-166`), after the transaction commits (`after_commit`), if `type == :parent_of` and both `from` (parent) and `to` (child) have non-`:none` `tracker_type` and non-blank `tracker_ref` in the same tracker workspace, schedule/run best-effort `Trackers.link_parent/2` (on `add`) or `Trackers.unlink_parent/2` (on `remove`).
   * **Best-effort rule:** Mirroring `SyncFields`, a tracker parent-link failure logs a warning / raises a deduplicated `:tracker_sync_failed` notification rather than rolling back the local `:parent_of` edge.
4. **Interaction with `tracker.child_policy` (`#1973`):**
   * Today, `InheritTrackerType` (`inherit_tracker_type.ex:7-22`) defaults `tracker.child_policy` to `:context_only`—a child filed under a tracked parent gets `tracker_type: :none` and `tracker_context_ref: parent.tracker_ref` (no upstream child ticket is minted).
   * **Contract:**
     * Under `:context_only` (and `:inherit_parent`), no upstream child ticket exists, so no upstream parent-child link is written; the child stays local in Wardmast while reading the parent epic via `tracker_context_ref`.
     * Under `:mint` (or when the caller explicitly passes `tracker_type` on create, or claims an upstream story and attaches it under a tracked epic via `dep_add`), the child has its own `tracker_ref` and **is** linked to the parent's native epic upstream.

### 2.2 Per-Tracker Mapping Table

| Tracker | Native Epic Create (`issue_type: :epic`) | Child Link on Create / Claim / Re-parent | Epic State & Progress (`auto_close` Sync) | Inbound Native Epic Claim (`claim` / `epic_for`) | Fallback When Unavailable |
|---|---|---|---|---|---|
| **Shortcut** | `POST /api/v3/epics` (`name`, `description`, `epic_state_id` from `GET /epic-workflow`); returns `"epic-<id>"`. | `POST /stories` with `"epic_id": id`; link/unlink via `PUT /stories/:id` (`%{"epic_id" => id \| nil}`). | `PUT /epics/:id` with `"epic_state_id"` mapped via `epic_status_map` (default `unstarted`/`started`/`done` types). Progress auto-computed by Shortcut from child stories. On local `auto_close: true`, `SyncTracker` closes `"epic-<id>"`. | `parse_ref("epic-1409")` or `.../epic/1409` → `fetch/1` (`GET /epics/1409`) → local `:epic` ticket (`tracker_type: :shortcut, tracker_ref: "epic-1409", auto_close: true` default) + optionally claim children via `GET /epics/1409/stories`. `epic_for/1` on a story mirrors into `tracker_type: :shortcut, tracker_ref: "epic-<id>"`. | N/A (Epics exist on all Shortcut plans). |
| **Jira** | `POST /rest/api/3/issue` with `"issuetype": %{"name" => "Epic"}` (configurable); returns `"PROJ-10"`. | `"fields": %{"parent": %{"key" => "PROJ-10"}}` on `POST /issue` or `PUT /issue/:child`. Unlink with `"parent": nil`. | Existing `Jira.transition/2` works on Epic keys; add optional `epic_status_map` / `epic_transition_graph` override if project uses a distinct Epic workflow. | Claiming a Jira Epic issue (`fields.issuetype.name == "Epic"`) creates local `:epic` (`tracker_type: :jira, tracker_ref: "PROJ-10", auto_close: true`); `epic_for/1` reads `fields.parent` (when parent is Epic) and attaches `parent_of`. | N/A (`Epic -> Story/Task` exists on all Jira Cloud plans including Free). |
| **Linear** | **Default (`parent_issue`):** `issueCreate` (with optional `"Epic"` label from `epic_label` config); returns `"ENG-10"`. **Opt-in (`project`):** `projectCreate`; returns `"project-<uuid>"`. | **Default:** `issueCreate`/`issueUpdate` with `parentId: parent_uuid`. Unlink with `parentId: null`. **Project mode:** `projectId: uuid`. | **Default:** existing `issueUpdate(stateId: ...)` + `guard_forward`. **Project mode:** `projectUpdate(statusId: ...)` mapped to `ProjectStatus` type (`backlog`/`started`/`completed`). | **Default:** claiming an issue with `"Epic"` label (or `children.nodes` non-empty) derives `:epic`; `epic_for/1` reads `issue.parent`. **Project mode:** `epic_for/1` reads `issue.project`, ref `"project-<uuid>"`. | N/A (Parent issues & Projects exist on all Linear plans). |
| **GitHub** | `POST /repos/:o/:r/issues` with `"type": "Epic"` (if repo/org `GET /issue-types` has it) + `"type: epic"` label; returns `"42"`. | `POST /repos/:o/:r/issues/:parent/sub_issues` with `{"sub_issue_id": child_db_id, "replace_parent": true}`. Unlink via `DELETE .../sub_issue`. | Standard `PATCH /repos/:o/:r/issues/:ref` (`open`/`in progress`/`closed`) — GitHub natively renders sub-issue completion rollup (`X of Y`) on the parent issue. | Claiming an issue with `type.name == "Epic"` or `"type: epic"`/`"epic"` label creates local `:epic` (`tracker_type: :github, tracker_ref: "42"`). `epic_for/1` checks `GET .../parent` first, falling back to `milestone-<n>` (read-only). | If `sub_issues` returns `403`/`404` (older GHES) or parent hits 100-child / 8-depth cap, log warning and post `"Parent epic: #<N>"` cross-link comment + `"epic:<N>"` note; do not fail local edge. |
| **GitLab** | **Premium/Ultimate (Group Epic mode):** GraphQL `workItemCreate` at configured `group_id` (`WorkItemType` = Epic); returns `"epic-<group>-<iid>"` (storing GID in snapshot/cache or resolving via group+iid). | **Premium/Ultimate:** `workItemUpdate` `hierarchyWidget: { parentId: epic_gid }` (or `workItemHierarchyAddChildrenItems`). | **Premium/Ultimate:** `workItemUpdate` state event (`CLOSE` / `REOPEN`) on the Epic Work Item. | **Premium/Ultimate:** `epic_for/1` reads `workItem.widgets` (`WorkItemWidgetHierarchy.parent`), returning `%{ref: "epic-<group>-<iid>", ...}`. | **GitLab Free fallback:** Detected automatically on `403` / missing Epic type (or forced via `epic_mode: "issue_links"`). Create a Project Issue with `"type: epic"` label (`POST /projects/:id/issues`, ref `"<iid>"`), and link children via `POST /projects/:id/issues/:child_iid/links` (`link_type: "relates_to"`) + cross-link note. (Optional `"epic_mode": "milestone"` for teams preferring Project Milestones.) |
| **None** | Local only (`tracker_type: :none`). | Local `:parent_of` edge only. | Local `auto_close: true` only. | N/A (`:not_supported`). | N/A. |

### 2.3 Epic State & Auto-Close Semantics

* **Inbound-created vs outbound-created epics:**
  * Outbound `:epic` created locally with `auto_close: true` (or toggled on later) closes locally when its last child closes (`Issue.maybe_auto_close/1`, `issue.ex:2483-2509`), passing `close_upstream: true`, which invokes `SyncTracker` → `Sync.close_and_verify/1` → closes the native epic upstream.
  * When an epic has `auto_close: false` ("owned" epic, `issue.ex:2455-2467`), closing all children notifies the coordinator (`epic_children_closed`) without closing the local or upstream epic until the operator closes it.
* **In-progress transition:** When any child of an open, native-tracked epic moves to `:active` (starts), the epic itself stays `:backlog`/`:open` locally (`@non_dispatchable_types [:epic]`), so its own `SyncTracker` never fires `:start`. **Design choice:** Optionally transition the upstream native epic from `:open` → `:in_progress` on first child `:start` (best-effort, gated by `tracker.sync_epic_progress`, default `true` for Shortcut/Jira/Linear where "In Progress" epics on the board are expected when children start). Never move a native epic backwards (`guard_forward` applies).

---

## 3. Migration Plan (Existing `"Epic:"` Stories → Native Epics)

Specifically targets existing epic-stories such as emricare **`sc-1409`** (*"Epic: multiple clinics (locations) within one organization"*, mirrored by **`emr-8dkbas`**) and any other epic-type local tickets bound to story/task refs across all workspaces.

### 3.1 Entry Point & Scope

Provide `Wardmast.Trackers.EpicMigration` exposed via `mix wardmast.migrate_epics` (and `arb tracker migrate-epics`), **dry-run by default** (`--apply` required to mutate anything).

**Candidate discovery per workspace** (filterable by `--workspace <name|id>` and `--ref <tracker_ref>`):
1. Local tickets where `issue_type == :epic` and `tracker_type != :none` and `tracker_ref` is **not** already a native epic ref (e.g., for Shortcut: bare integer string `"1409"` rather than `"epic-1409"`; for Jira: `fields.issuetype.name != "Epic"`; for GitHub: missing `type == "Epic"` / sub-issues; for GitLab Premium: project issue rather than group epic).
2. Optional `--scan-upstream` flag: search the workspace tracker for open stories whose title starts with `"Epic:"` (case-insensitive) or carries an `"epic"` label that aren't yet linked to a local `:epic` ticket.

### 3.2 Dry-Run Output

Running without `--apply` makes **read-only** API calls and prints + writes a JSON plan artifact (`$TMPDIR` or `--plan-out <path>`):
* Each candidate: `{workspace_id, local_epic_id, old_tracker_ref, old_url, title, child_tasks: [{id, tracker_ref, state}], unmatched_local_children: [id], upstream_story_links: [...], proposed_action}`.
* Flags any child whose `tracker_ref` is missing (`:context_only` children) — those update `tracker_context_ref` locally without creating new upstream stories unless `--mint-children` is explicitly passed.
* Checks rate-limit headroom before proceeding.

### 3.3 Apply Execution (Per Candidate, Idempotent)

1. **Idempotency check:** Inspect local epic notes/metadata and search upstream for an existing native epic matching `[migrated-from:<old_ref>]` or identical title before creating a duplicate.
2. **Create native epic (Shortcut example for `sc-1409`):**
   * Fetch old story `GET /stories/1409` + `GET /stories/1409/comments`.
   * Determine target epic workflow state (`unstarted` if open, `started` if any child is active/closed and epic open, `done` if local epic is already `:closed`).
   * `POST /api/v3/epics` with `name` (preserving original title, or stripping `"Epic: "` only if `--strip-prefix` is passed; default: keep verbatim to preserve searchability), `description` (original description + provenance footer `Migrated from story sc-1409 (Wardmast emr-8dkbas)`), `owner_ids`, `label_ids`, `epic_state_id`. Receive `new_epic_id` (e.g., `1580`) → `new_ref = "epic-1580"`.
   * Copy key comments / PR links from old story onto `POST /epics/1580/comments` as a single digest comment (avoids spamming N requests against Shortcut's 200 req/min limit).
3. **Move child stories under the new native epic:**
   * Collect all `tracker_ref`s of `:parent_of` children (plus any Shortcut `"story_links"` on `1409` if `--adopt-linked-stories` is set).
   * Call `PUT /api/v3/stories/bulk` (`{"story_ids" => [...], "epic_id" => new_epic_id}`) in chunks of 50 (staying well under rate limits). For Jira/Linear/GitHub/GitLab, patch each child's parent sequentially with rate-limit pacing.
4. **Re-point local database records (single SQLite transaction):**
   * Update local epic (`emr-8dkbas`): set `tracker_ref = "epic-#{new_epic_id}"`, refresh `tracker_snapshot` (`TrackerResync.initial_snapshot/1` from the newly created native epic), and append audit note recording `old_tracker_ref` (`"1409"`).
   * Update all `:parent_of` children (and any descendants) whose `tracker_context_ref == old_ref` (`"1409"`) to `tracker_context_ref = "epic-#{new_epic_id}"`.
5. **Dispose of the old story (`sc-1409`) — Archive + Cross-Link (Never Delete):**
   * **Policy:** Post a comment on the old story (`POST /stories/1409/comments`): *"Superseded by native Epic #<new_epic_id> (<app_url>); migrated by Wardmast (`emr-8dkbas`)."*
   * Move the old story to `done` (`workflow_state_id`) and set `"archived" => true` via `PUT /stories/1409` (default `--old-story=archive`; alternative `--old-story=close` leaves it unarchived in `Done` if the team prefers).
   * **Why never delete:** External URLs, git commit messages (`[sc-1409]`), Slack threads, and Wardmast paper-trail history remain intact without 404s, while archiving removes `sc-1409` from active Shortcut boards and `list_open/1`.
6. **Persist rollback manifest:** Write `migration-manifest-<timestamp>.json` containing exact before/after state for every mutated local row and upstream item.

### 3.4 Rollback Plan

If a migration run must be reverted (partial failure or operator decision), run `mix wardmast.migrate_epics --rollback <manifest.json>`:
1. **Local DB:** Restore `tracker_ref` (e.g. `"1409"`), `tracker_snapshot`, and children's `tracker_context_ref` from the manifest.
2. **Upstream children:** `PUT /api/v3/stories/bulk` setting `"epic_id" => previous_epic_id` (usually `null`) for each moved child story.
3. **Old story (`sc-1409`):** `PUT /api/v3/stories/1409` with `"archived" => false` and original `workflow_state_id`, and post a rollback note comment.
4. **New native epic (`epic-<new_epic_id>`):** Archive it (`PUT /api/v3/epics/<new_id>` with `"archived" => true`, or delete if zero un-migrated stories were added after migration) and log the manifest state as `rolled_back`.

### 3.5 As Implemented (Ticket 3)

`Wardmast.Trackers.EpicMigration` (`plan/1`, `apply/1`, `rollback/2`), reached through `mix wardmast.migrate_epics`, `Wardmast.Release.migrate_epics/1` and `arb tracker migrate-epics` (`POST /api/tracker/migrate_epics`, coordinator tier; no MCP twin by design — a one-shot operator migration whose manifest the operator keeps).

* **Shortcut only.** Epics on other trackers are listed under `"skipped"` (`unsupported_tracker`).
* **Dry-run is the default** and issues `GET`s only. `--apply` writes the manifest (`--manifest`, default `migration-manifest-<timestamp>.json`) after every candidate. `--rollback <manifest>` acts immediately (add `--dry-run` to preview) and rewrites the manifest with each entry's status.
* **Idempotency:** a migrated epic's ref is `epic-<id>`, so it is no longer a candidate; an interrupted run is resumed by finding the already-created epic via its `[migrated-from:<old_ref>]` description marker (a reused epic is not archived on rollback); rollback skips `rolled_back` entries.
* **Not done:** `--scan-upstream`, `--mint-children`, `--adopt-linked-stories`, `--strip-prefix`, and label copy. Context-only children only have `tracker_context_ref` re-pointed. A child unreadable upstream blocks its epic (`proposed_action: "blocked"`) rather than being skipped.
* Local re-pointing uses the internal `Issue :repoint_tracker` action (no `SyncFields` echo upstream).

---

## 4. Cross-Cutting Interactions

### 4.1 `tracker_sync` and `TrackerResync` (`claim.ex:924-1196`, `tracker_resync.ex`)

* **Open-task scan (`claim.ex:928-969`, `1125-1137`):** `build_plan/4` reads every open task with `tracker_type == ^type and not is_nil(tracker_ref)`. Once mirrored epics carry `tracker_type: :shortcut` and `tracker_ref: "epic-1409"`:
  * `fetch_open_issues/2` (`claim.ex:1009-1016`) calls `adapter.fetch("epic-1409")` → Shortcut routes `"epic-*"` to `GET /epics/1409`.
  * **Reassignment close guard (`claim.ex:944-960`, `997-1005`):** Currently, any open task absent from `list_open` whose `assignees -- [current_user_id]` is non-empty proposes `{:close, task.id, "tracker issue ... reassigned"}`. **Required guard:** Skip the reassignment-close arm for `issue_type == :epic` (or when `assignees == []`, which is already safe, and for epics where multiple PMs may co-own an epic in `owner_ids` without intending to close the Wardmast epic).
  * **Resync (`TrackerResync.observe/2`, `tracker_resync.ex:88-96`):** Works seamlessly once `adapter.extract_title/1`, `extract_description/1`, `issue_status/1`, and `extract_priority/1` handle epic payloads (`%{"name" => ..., "completed" => ...}`). Note `extract_priority/1` returns `nil` for Shortcut Epics (epics have no custom `"Priority"` field unless configured), which `TrackerResync.decide_open/3` (`tracker_resync.ex:158-161`) already skips safely without overwriting local priority.
* **Inbound bulk/auto-claim (`claim.ex:931-939`):** `list_open/1` continues to return claimable **stories/issues**, not epics, so `tracker_sync` does not unexpectedly auto-claim every epic owned by the user; epics enter Wardmast via `mirror_epic/4` (when a child is claimed), explicit `arb claim epic-<id>`, or outbound `Issue.create`.

### 4.2 Close Propagation (`SyncTracker`, `task_sync_upstream_close`, `build_drift`)

* **`maybe_auto_close/1` (`issue.ex:2483-2509`):** Passes `close_upstream: true` when closing an `auto_close: true` epic → `RecordCloseIntent` sets `close_upstream_expected: true` → `SyncTracker` (`sync_tracker.ex:116-127`) calls `Sync.transition_event(epic, :closed)` and `Sync.verify_closed(epic)`.
* **`Sync.upstream_closed?/2` & `already_at_target?/2` (`sync.ex:388-408`, `545-565`):**
  * Shortcut Epics expose `%{"completed" => true}` (matching `:shortcut` at `sync.ex:403`, `564`).
  * GitHub/GitLab/Jira/Linear epics use the same closed check as issues (except GitLab Group Epics / Linear Projects if used, which need a `WorkItem.state == "CLOSED"` / `ProjectStatus.type == "completed"` clause in `upstream_closed?/2` and `already_at_target?/2`).
* **`task_sync_upstream_close` (`mcp/tools/task.ex:1042-1051`, `issue.ex:735-756`):** Calls `:sync_upstream_close` (`SyncTracker` with `force: true`). Once `transition/2` and `fetch/1` route `"epic-<id>"` refs, `task_sync_upstream_close` and `Claim.build_drift/3` (`claim.ex:1029-1049`) repair drifted epic closes identically to story closes! Note `Claim.close_meant_to_propagate?/1` (`claim.ex:1085-1091`) allows `:epic` (it only exempts `no_pr_type?` which is `:task | :research`, and `review_only`).

### 4.3 Claim Dedup & `tracker_context_ref` (`dedup.ex`, `inherit_tracker_type.ex`, `dispatch.ex`, `pr_title.ex`, `branch_namer.ex`)

* **`Dedup.check/3` (`dedup.ex:51-118`) and `Create.local_child?/1` (`create.ex:144-148`):** When a child is created under a tracked epic with default `child_policy: :context_only`, `local_child?/1` skips `search_by_title` upstream (good—no upstream story is minted). When `child_policy: :mint`, `search_by_title` runs normally against stories/issues.
* **Context fetching (`dispatch.ex:6337-6371`, `external_review.ex:1559-1590`):** Both call `adapter.fetch(issue.tracker_context_ref)` directly! Therefore `Shortcut.fetch("epic-1409")` **must** accept `"epic-<id>"` and query `GET /epics/1409`, so context-only children of a Shortcut Epic receive the Epic's title and description in worker/reviewer prompts.
* **Branch & PR naming (`branch_namer.ex:85-90`, `pr_title.ex:66-78`):** `BranchNamer.ref_for/1` and `PRTitle.ticket_key/1` use `tracker_ref` else `tracker_context_ref`. With `tracker_ref = "epic-1409"`, a context-only child produces `feature/epic-1409-emr-xyz-...` and `feat: [epic-1409] ...`—clean, unambiguous, and distinct from story `[sc-1409]`.
* **`Claim.find_or_create_epic/2` dedup (`claim.ex:674-699`):** Must match existing local epics by `workspace_id == ^workspace.id and issue_type == :epic and tracker_ref == ^ref` regardless of whether `tracker_type` is `:none` (legacy) or `type` (upgraded), and upgrade `tracker_type: :none` → `type` on claim when native epic sync is enabled, preventing duplicate local epic tickets.

### 4.4 `issue_type` Derivation & `"epic-<id>"` Refs vs Story IDs

* **Derivation on `Claim` (`claim.ex:721`, `828-837`):**
  * **Shortcut:** `Shortcut.extract_issue_type/1` adds a clause matching Epic payloads (e.g., `%{"epic_state_id" => _}` or `%{"stats" => _, "milestone_id" => _}` without `"story_type"`) → `{:ok, :epic}`. Story payloads keep `"bug" | "feature" | "chore"`.
  * **GitHub:** `GitHub.extract_issue_type/1` (`github.ex:446`, `466-499`) already maps `"type: epic"` / `"epic"` labels; extend to check `issue_map["type"]["name"]` (GitHub native Issue Types) first, matching `"epic"` case-insensitively.
  * **Jira:** Implement `Jira.extract_issue_type/1` mapping `fields.issuetype.name` (`"Epic" -> :epic`, `"Bug" -> :bug`, `"Story" -> :feature`, `"Task" / "Sub-task" -> :chore`).
  * **Linear:** Implement `Linear.extract_issue_type/1` checking issue labels (`"Epic" -> :epic`, `"Bug" -> :bug`, etc., respecting `no_pr_type?` safety per `tracker.ex:284-288`).
  * **GitLab:** Implement `Gitlab.extract_issue_type/1` checking `workItemType.name == "Epic"` or `"type: epic"` / `"epic"` labels (matching GitHub's explicit-vs-bare rules).
* **`"epic-<id>"` ref namespace (`Shortcut`, `GitLab`):**
  * Shortcut Epics and Stories have **overlapping integer ID spaces** (Story #1409 and Epic #1409 can both exist in the same Shortcut workspace). Keeping the `"epic-<id>"` prefix on `tracker_ref` (already established by `Shortcut.epic_for/1` at `shortcut.ex:515`) is mandatory to avoid collisions.
  * `Shortcut.parse_ref/1` (`shortcut.ex:200-217`) must accept `"epic-1409"`, `"sc-epic-1409"`, and `https://app.shortcut.com/<org>/epic/1409` → `{:ok, "epic-1409"}`.
  * `Shortcut.link_for/1` (`shortcut.ex:197`) must return `"https://app.shortcut.com/epic/#{id}"` for `"epic-<id>"`.

---

## 5. Proposed Implementation Tickets (Priority Order, Shortcut First)

All implementation tickets below are designed to land sequentially without breaking existing story sync.

### Ticket 1 (`bd-dy6s1z` · P1 · D3 · `feature`): Core `Tracker` parent/epic seams + Native Shortcut Epics outbound & `"epic-<id>"` routing
* **Depends on:** none
* **Scope:**
  * Extend `Wardmast.Trackers.Tracker` (`create_attrs` `:parent_ref`, optional `link_parent/2`, `unlink_parent/2`) and `Wardmast.Trackers` dispatchers.
  * Update `CreateUpstream.build_attrs/1` (`create_upstream.ex:152-157`) to pass `:issue_type`, `:priority`, and `:parent_ref` (from committed `:parent_of` parent); topologically sort `BatchCreate.finish/3` so parent epics mint before children.
  * Update `Wardmast.Trackers.Shortcut`: `create/1` POSTs `/epics` for `:epic` (returning `"epic-<id>"`) and sets `"epic_id"` + `"story_type"` on `/stories`; route `"epic-<id>"` in `fetch/1`, `transition/2` (`GET /epic-workflow`), `update_fields/2`, `add_comment/2`, `check_prior_claim/1`, `signal_claim/3`, `link_for/1`, `parse_ref/1`, `list_transitions/1`, `extract_issue_type/1`; implement `link_parent/2` & `unlink_parent/2` via `PUT /stories/:id`.
* **Acceptance Criteria:**
  * Creating an `issue_type: :epic` task in a `:shortcut`-tracked workspace creates a native Shortcut Epic via `POST /api/v3/epics` and persists `"epic-<id>"` as `tracker_ref` (`Req.Test` verified).
  * Creating a child task with `parent_id` pointing to that epic and `tracker_child_policy: :mint` (or explicit `tracker_type: :shortcut`) creates a Shortcut story with `"epic_id": <id>`.
  * `Shortcut.fetch/1`, `transition/2`, `update_fields/2`, `add_comment/2`, `link_for/1`, and `parse_ref/1` all accept `"epic-<id>"` and epic URLs without hitting `/stories`.
  * `BatchCreate` with an epic + children mints the epic first and links every child story in the same batch.
  * Existing Shortcut story tests pass unchanged.

### Ticket 2 (`bd-16b4az` · P1 · D3 · `feature`): Shortcut inbound epic claim, `:parent_of` re-parent sync, `tracker_sync`/`resync`, and epic `auto_close` upstream propagation
* **Depends on:** Ticket 1
* **Scope:**
  * Hook `Dependencies.add/4` and `Dependencies.remove/3` (post-commit, best-effort) to call `Trackers.link_parent/2` / `unlink_parent/2` for `:parent_of` edges where both endpoints have `tracker_ref`.
  * Update `Claim.claim_with_owner/3` and `Claim.find_or_create_epic/2` so claiming `"epic-<id>"` creates/finds a `:shortcut`-tracked `:epic` (`auto_close: true`), and `mirror_epic/4` upgrades legacy `:none` epic mirrors without duplicating them.
  * Guard `Claim.plan/1` (`close_reason` / `TrackerResync`) so epics are never auto-closed by reassignment, while `SyncTracker` / `maybe_auto_close/1` / `task_sync_upstream_close` close and verify Shortcut Epics (`%{"completed" => true}`).
* **Acceptance Criteria:**
  * Adding or removing a `:parent_of` edge between two Shortcut-tracked tasks updates `"epic_id"` on the child story via `PUT /stories/:id`.
  * Closing all children of an `auto_close: true` Shortcut-mirrored epic closes the local epic and transitions + verifies the upstream Shortcut Epic to its `"done"` workflow state; `task_sync_upstream_close` works on closed `"epic-<id>"` tasks.
  * Claiming `epic-1409` creates a local `issue_type: :epic` ticket with `tracker_type: :shortcut, tracker_ref: "epic-1409"`; `tracker_sync` resyncs title/description edits and never closes an epic due to `list_open` absence.
  * `Dispatch` and `ExternalReview` fetch `"epic-<id>"` context cleanly for `:context_only` children.

### Ticket 3 (`bd-7b893s` · P1 · D3 · `feature`): Dry-run-first migration + rollback for legacy `"Epic:"` stories (e.g. `sc-1409`) to native Shortcut Epics
* **Depends on:** Tickets 1, 2
* **Scope:**
  * Implement `Wardmast.Trackers.EpicMigration` + `mix wardmast.migrate_epics` (and `arb tracker migrate-epics`) with `--dry-run` default, `--apply`, `--workspace`, `--ref`, `--old-story=archive|close`, and `--rollback <manifest>`.
  * Convert local `:epic` tickets backed by story refs (e.g. `emr-8dkbas` / `sc-1409`) into native Shortcut Epics, bulk-attach child stories via `PUT /stories/bulk`, re-point `tracker_ref` / `tracker_context_ref` / `tracker_snapshot`, archive+comment the old story, and emit a rollback manifest.
* **Acceptance Criteria:**
  * Default invocation runs strictly read-only, detects story-backed epics (`issue_type: :epic` with non-`"epic-"` ref), and outputs a complete plan with zero upstream or DB writes.
  * `--apply` creates the native Shortcut Epic, moves all child stories via `PUT /stories/bulk`, updates local `tracker_ref` to `"epic-<id>"` and children's `tracker_context_ref`, comments + archives the old story, and writes a JSON rollback manifest; re-running is idempotent.
  * `--rollback <manifest>` restores local `tracker_ref`/`tracker_context_ref`/`tracker_snapshot`, clears `epic_id` on moved stories, un-archives the old story, and archives the created epic (verified in `Req.Test` end-to-end test).

### Ticket 4 (`bd-7udujq` · P2 · D2 · `feature`): Jira native `Epic` issue type, unified `fields.parent` linking, and inbound `epic_for/1`
* **Depends on:** Ticket 1
* **Scope:**
  * Update `Wardmast.Trackers.Jira`: map `:epic` → `issuetype: %{"name" => "Epic"}` (configurable), set `"fields.parent": %{"key" => parent_ref}` on create / `link_parent/2` / `unlink_parent/2` (no deprecated `customfield_10014`), implement `extract_issue_type/1`, `epic_for/1`, and `search_stories({:epic, key})` (`parent = "KEY"`).
* **Acceptance Criteria:**
  * `Jira.create/1` with `issue_type: :epic` creates an `"Epic"` issue; child creation/re-parenting sets `"fields.parent"` via REST v3 (`Req.Test` verified).
  * `Jira.epic_for/1` and `extract_issue_type/1` derive parent epics and `:epic` issue types on claim.

### Ticket 5 (`bd-27nq83` · P2 · D3 · `feature`): Linear parent-issue (`parentId`) epic hierarchy and optional Project mode
* **Depends on:** Ticket 1
* **Scope:**
  * Update `Wardmast.Trackers.Linear`: default `parentId` linking on `issueCreate` / `issueUpdate` (with optional `"Epic"` label), `epic_for/1` reading `parent`, `extract_issue_type/1`, and flattened `search_stories({:epic, ref})` under the 10,000-point GraphQL complexity cap; plus opt-in `epic_mode: "project"` (`projectCreate`, `projectUpdate`, `projectId`).
* **Acceptance Criteria:**
  * Creating an `:epic` in Linear creates a parent issue (labelled `"Epic"` when configured) and links `:mint` / re-parented children via `parentId` (`Req.Test` verified).
  * `search_stories({:epic, ref})` uses flat `parent.id` filtering and keeps query complexity bounded; `project` mode creates/links Linear Projects when enabled.

### Ticket 6 (`bd-4pvge3` · P2 · D3 · `feature`): GitHub native Sub-issues linking, Issue Types support, and Milestone fallback
* **Depends on:** Ticket 1
* **Scope:**
  * Update `Wardmast.Trackers.GitHub`: set `"type"` on create when repo/org `issue-types` exposes `"Epic"` (keeping `"type: epic"` label), implement `link_parent/2` & `unlink_parent/2` via `POST .../sub_issues` / `DELETE .../sub_issue` (resolving integer `.id`, handling 100-child / 8-depth limits gracefully), `search_stories({:epic, number})`, and `epic_for/1` reading `.../parent` with existing Milestone read fallback.
* **Acceptance Criteria:**
  * Child issues created or `:parent_of`-linked under a GitHub-tracked epic are attached via `POST /repos/:o/:r/issues/:parent/sub_issues` using integer `sub_issue_id` (`Req.Test` verified).
  * `GitHub.epic_for/1` prefers native parent issue and preserves `"milestone-<n>"` read compatibility; `403`/`422` sub-issue limits degrade cleanly with a cross-link comment fallback.

### Ticket 7 (`bd-3mcjfh` · P3 · D4 · `feature`): GitLab Group Epics (Work Items GraphQL, Premium/Ultimate) with Free-tier Issue-Link fallback
* **Depends on:** Ticket 1
* **Scope:**
  * Update `Wardmast.Trackers.Gitlab`: implement Group-level Epic Work Items (`workItemCreate`, `workItemUpdate` `hierarchyWidget`, `"epic-<group>-<iid>"` refs) for Premium/Ultimate workspaces with `group_id` configured, auto-detecting `403`/missing Epic type (or `epic_mode: "issue_links"`) on GitLab Free to fall back to Project Issues (`"type: epic"` label) + `POST /projects/:id/issues/:iid/links`, plus `extract_issue_type/1`, `epic_for/1`, and `search_stories/1`.
* **Acceptance Criteria:**
  * On Premium/Ultimate config, `:epic` tickets create Group Epic Work Items via GraphQL and attach child issues via `hierarchyWidget`; on Free (`403`), falls back seamlessly to Project Issue + issue links without failing ticket creation (`Req.Test` verified).
  * `Sync.upstream_closed?/2` and `SyncTracker` close both Work Item Epics and fallback Project Issues accurately.
