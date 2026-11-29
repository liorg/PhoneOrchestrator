# Plan table → `guide/25-plans.md`, on save

When a plan or a rental price is saved in `/plans.html`, PhoneOrchestrator
rewrites the price table in `guide/25-plans.md` in `liorg/scenariobot-docs`
through the GitHub contents API. The published chapter cannot drift from the
`plans` table any more.

## Files in this drop

| File | Goes to |
|---|---|
| `phone-orchestrator/Services/GuideDocSync.cs` | **new** — renders the tables and commits them |
| `phone-orchestrator/Controllers/AdminController.cs` | replaces yours — two `QueueSync` calls, the retry endpoint, `GuideDocSync` injected |
| `phone-orchestrator/Program.cs` | replaces yours — `docs_github_token` in the secret loop, `GuideDocSync` registered |
| `phone-orchestrator/wwwroot/plans.html` · `plans.js` | the **↻ רענון המחירון המפורסם** retry button |
| `guide/25-plans.md` | the markers + a `## The plans` section |
| `guide/index.json` | rebuilt (one new section entry) |
| `orchestrator/07-back-office.md` | the sync, `/unwanted.html`, the opt-out endpoints |
| `18-plans-billing.md` | that the published table is generated |

## Only what is between the markers changes

```markdown
<!-- plans:begin — generated from the plans table; edits between the markers are overwritten -->
| Plan | Per month | Phones | Bots (agents) | Schedules | API | Parallel executions | Monitoring |
...
*Last updated 2026-11-27.*
<!-- plans:end -->
```

The prose, the screenshot, the limits table and everything else in the chapter
are left byte for byte. **Remove the markers and the sync declines and logs**
rather than guessing where the table goes. Anything you type between them is
gone at the next save — prose about the plans belongs outside.

I seeded the block with Free $0 / Basic $49 / Advanced $149 / Enterprise custom
and 1 h $5 · 3 h $15 · 8 h $40 · 24 h $120. **Check those against your rows** —
the first save overwrites them with the truth either way.

## How the columns render

| Column | Rendered |
|---|---|
| `price` null | `Custom` (rental: `—`, and `$0` → `Free`) |
| `phones` · `bots` · `schedules` null | `∞` |
| `api` · `load_test` · `monitoring` | `✓` / `—` |
| `is_active = false` | the row is left out |
| order | plans by `sort`, rentals by `hours` |

## Setup

```bash
# fine-grained PAT, Contents: read & write on liorg/scenariobot-docs, nothing else
printf '%s' 'github_pat_...' | docker secret create docs_github_token -
```

| | |
|---|---|
| token | `/run/secrets/docs_github_token` (in your existing secret-file loop), else `Docs__Token` |
| repo · path · branch | `Docs__Repo`, `Docs__Path`, `Docs__Branch` |
| off | no token, or `Docs__Enabled=false` |

**No token = the feature is off**, logged once, nothing broken. That is what you
want on staging — a staging box must not commit to the public docs repo.

## It cannot fail a save

`QueueSync` is fire-and-forget. The RPC answers the browser; the commit happens
after it, on a background task that catches everything and logs at Warning.
GitHub down, token expired, a `409` — the catalogue is still correct and only
the document is stale, which is the right way round. The retry button calls
`POST /api/admin/docs/plans/sync` and answers `{ ok }` so you can see.

The commit gate is **static**, not per-instance: two rows saved in quick
succession would otherwise read the same blob `sha` and the second would lose.

Commits land as `docs: refresh the plan table (plan basic)` by
`grossman.bot docs bot <contact@grossman.bot>`, so `git log` on the docs repo
reads as an audit trail next to `catalog_history`.

## Verified

I ported `BuildBlock` / `TryReplaceBlock` to Python and ran them against the
real chapter: with your current rows the generated block reproduces the
committed file **byte for byte**, replacing it twice changes nothing, a
hand-edit inside the markers is overwritten, the prose outside survives, and a
chapter with the markers removed is declined. No `dotnet` here, so the C# is
unbuilt — the logic is what was checked.

## Two things that need you

**The `/plans.html` column header says "בוטים לטלפון" — bots *per phone*.** The
quota counts `tag = 'active'` contacts across **all** of a user's phones
(`18-plans-billing.md`, "What counts"), which is what the guide says too. The
header is the bug, not the limit; I left the docs alone and filed it.

**`PlanName` maps a closed set of ids** — `free`, `basic`, `advanced`, `pro`,
`business`, `enterprise` — and falls back to the id capitalised. Add a plan id
outside that set and the published name is `Starter plus`, not `Starter Plus`.
