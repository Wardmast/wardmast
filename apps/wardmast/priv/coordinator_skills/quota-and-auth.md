---
name: quota-and-auth
description: Agent CLI auth expiry, 429 vs 529 rate limits, and reading the quota gauge. Use when workers fail in a batch, report rate limits, or the board stops dispatching.
---
# Quota, rate limits, and agent auth

## Agent CLI auth expires silently

The agent CLI's OAuth session on the host expires periodically. Once it does,
every worker spawn 401s ("Invalid authentication credentials") with no
distinct alert; each just fails as a generic error. If a whole batch fails the
same way at once, check this first.

- **Fix:** log in again on the host (the agent CLI's own `/login`). Workers
  pick the credentials up automatically.
- **Pre-flight before a batch:** `echo hi | claude --print` (or your
  provider's equivalent) must respond, not 401.

## "Rate-limited" at low usage is probably a 529, not a 429

Wardmast lumps HTTP 429 (you are rate-limited) and 529 (the provider is
overloaded) into one `:rate_limited` category. If the gauge shows low
utilization and `allowed`, the error is almost certainly a provider-side 529
on the premium model, the most capacity-constrained one, where D3+ work routes
by default.

Re-dispatch with `--model sonnet` (or another non-premium tier). Work in
progress survives in the worktree: resume with "review the diff, continue,
don't restart". Do not burn dispatch attempts on quota theories before you
have read the gauge.

## Reading the gauge

```
mcp__wardmast__quota_get()      # CLI fallback: arb quota
```

It reports `utilization_5h` / `status_5h` and `utilization_7d` / `status_7d`
with reset times: a **rolling 5-hour / 7-day cap**, not a requests-per-minute
limit.

- Low 5h utilization, `allowed`, yet errors: the 529 case above.
- A **burst of concurrent dispatches** can trip the per-minute limit while the
  5h gauge reads low. Keep concurrent `--provider claude` workers modest
  (about 3) to avoid recompile and API storms.
- **Anthropic is the only provider the gauge covers.** For Gemini or other
  providers `quota_get` says nothing; "gauge looks fine" does not mean they are.

## The board self-throttles on quota

Cards in Ready, nothing dispatching, scheduler not paused: usually
**quota-held**, not a bug. The board throttles itself near 85% 5h utilization
(the card reads `blocked - quota ...`) and resumes at the window reset. Verify
with `quota_get` before concluding something is stuck, and do not force-dispatch
while the gauge shows `rejected`: you will only collect 429s.
