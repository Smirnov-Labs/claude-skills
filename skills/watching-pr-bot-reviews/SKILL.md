---
name: watching-pr-bot-reviews
description: "Use when waiting for or reading a GitHub PR's bots (Codex, the Architecture Review or SAR, CI) with prbots: after a push, before merging, when asked \"what did the bots say\", or before writing a sleep loop around `gh api` or `gh pr view`. Also use when you need the state of one or many PRs (open, draft, merged, head commit, checks, can it merge, review decision, unresolved threads) before running `gh pr view --json` or `gh pr checks`."
---

# Watching PR bot reviews

**Never hand-roll a poller for PR bots** — no `until gh api …; do sleep 30; done`, no
`wait-codex.sh`. A 2026-10-16 transcript audit found 365 such waits across ~30 sessions
(~800K output tokens, ~133M context tokens re-read), re-written after every push, keyed on
five different "done" signals — and three PRs merged code Codex never reviewed.
Use `prbots`, which ships in this skill's `bin/` and is on PATH wherever skillsync installed
it (otherwise call `<this skill's base directory>/bin/prbots` by its full path, from the PR's checkout).

| Situation | Run | How |
|---|---|---|
| Just opened the PR | `prbots wait <PR>` | Bash `run_in_background: true` |
| Just pushed to an open PR | `prbots wait <PR> --trigger` | Bash `run_in_background: true` |
| "What did the bots say?" / before merging | `prbots <PR>` | foreground, ~6-line digest |
| Is it open, merged, can it merge, what do the checks say? | `prbots <PR>` (the first line) | foreground |
| Several PRs, in one repo or many | `prbots list <PR> <PR> -R owner/repo`, or PR URLs | foreground, one line each |
| All open PRs in a repo, or only yours | `prbots list -R owner/repo [--mine]` | foreground |

`<PR>` = number or PR URL (default: the current branch's PR); add `-R owner/repo` when cwd
isn't the repo. After starting a background `wait`, **do not poll it** — no sleep, no tailing
its output, no re-checking with `gh`. You are notified when it exits; its output is the digest.

This skill reads and waits; it never commits or pushes. To drive a PR to clean (fix → push →
wait, repeated), the user runs `/pr-fix`.

## A PR's state: prbots, not gh pr view

Do not run `gh pr view --json state,mergeable,…` or `gh pr checks` to get a PR's state, and do
not parse their JSON by hand. `prbots <PR>` starts with one line that holds the state, and
`prbots list` gives one line for each of many PRs. Both read GitHub in batched GraphQL calls: 20
PRs take one call. Add `--json` to get the same facts as data.

Raw `gh` is still right for these jobs:

- the diff: `gh pr diff <PR>`
- the PR body: `gh pr view <PR> --json body`
- comments and reviews in full: `gh pr view <PR> --comments`, or `gh api` (prbots shows only the
  bots' findings)
- any write: `gh pr comment`, `gh pr edit`, `gh pr ready`, `gh pr review`, `gh pr merge` (to merge, use
  `prland`)

## In Orca

If `ORCA_CLI_COMMAND` is not set, skip this section. If it is set, run these two commands once the PR is open:

```sh
"$ORCA_CLI_COMMAND" reference add <PR URL> --worktree current --json
"$ORCA_CLI_COMMAND" worktree set --worktree current --workspace-status in-review --json
```

The first command links the PR to your workspace, so `reference find <PR URL>` finds the workspace and its agent.
The second command moves the card to in review. `current` is the workspace that holds your shell's directory. If
your shell is in a different checkout, use `--worktree path:<the PR's worktree>`. If an update fails, continue.

A bot with GitHub events can use them to decide when to look. For example, this one-time wait runs the bot once,
when a check on the PR fails:

```sh
"$ORCA_CLI_COMMAND" automations create --bot <bot> --name <name> --once \
  --on "github.ci_failed subject=<owner/repo>#<n>" --prompt "<what to do>" --json
```

`github.pr_conflicted` takes the same `subject=`. The other events, such as `github.pr_merged`, and the flags are in
`"$ORCA_CLI_COMMAND" skills get orca-cli --reference references/automations.md`. An event only tells the bot when to
look. Before you merge, `prbots` must give the verdict.

## Why `--trigger` after a push

Neither bot re-reviews a push by itself: Codex runs on PR open / ready-for-review / an
`@codex review` comment; the SAR on open / ready-for-review / an `@architect-run` comment,
never on push. `--trigger` posts those comments once per HEAD, only when no review of HEAD
is running or already requested. Without it, `wait` exits 2 within ~75s once it is clear no
review will start, instead of sitting out the timeout. If your checkout is the pushed PR
branch, `wait` first waits for GitHub to show that SHA, so a wait started right after
`git push` never reads the previous commit's review. A failed Codex review of HEAD (over its
usage limit, say) counts as not reviewed; if it failed after an `@codex review`, `wait` exits 2
at once, and you retry by hand later.

## Reading the result

```
PR #42 · Fix session timeout · acme/webapp · OPEN · HEAD 56d1b7b · fix/session-timeout → main · can merge · approved
codex  ✗ 1 finding(s) @56d1b7b (P2×1) · PR opened
         P2 src/auth/session.ts:51  Expire refresh tokens on logout
sar    ✓ No issues found · severity 0/4 · blockers false · 01:22Z
ci     · no checks
verdict FIX — codex P2 src/auth/session.ts:51
```

The first line is the PR's state:

- `OPEN`, `OPEN (draft)`, or `MERGED`/`CLOSED` with the time.
- Whether it can merge: `can merge`; `no conflicts`, maybe with GitHub's merge state (`blocked`,
  `behind`, `unstable`); `conflicts`; or `mergeable unknown`. Unknown means GitHub is still
  working it out, so ask again in a few seconds. Merged and closed PRs show none of these.
- The review decision: `approved`, `changes requested`, `needs review`, or `no review rule`
  (the base branch requires no review).

| verdict (wait exit) | meaning | do |
|---|---|---|
| CLEAN (0) | every needed bot reviewed HEAD, nothing open | may merge; show the digest to the user |
| FIX (1) | open P2 / SAR advisory | fix, or reply on the thread with the reason; then push + `wait --trigger` |
| BLOCK (1) | open P0/P1, SAR blockers or severity ≥3, CI failure | must fix (or reply with the reason) before merging |
| PENDING (2) | a needed bot hasn't reviewed HEAD | read the `x …` line: timed out / needs `--trigger` / PR head not updated. **Never merge on PENDING** |

A finding is handled once its thread is resolved or has a non-bot reply (shown `[replied]` /
`[resolved]`). Don't declare a PR done without showing the user the digest, even when it is
CLEAN. `--full` adds finding bodies + the full SAR; `--json` emits the machine payload.
`status` always exits 0; errors exit 3. Other flags: `--need codex,sar,ci|all`
(default codex, + sar if the repo has an architecture-review workflow; `status` adds ci),
`--timeout 30m`, `--interval 30` (one GraphQL call per poll), `--sha SHA`, `--dry-run`
(print trigger comments instead of posting).

Codex can also post a review's findings in one plain PR comment, which the digest links. That
comment has no thread to resolve. It counts until Codex reviews again and finds nothing, so
after the fix, push and run `wait --trigger`.

## Many PRs: prbots list

```
$ prbots list 42 43 44 45 -R acme/webapp
acme/webapp#42  open   56d1b7b  ✓ 3 passed                       2 unresolved  approved           can merge              3h ago   Fix session timeout
acme/webapp#43  draft  a1b2c3d  ✗ e2e, lint +1 more · 1 pending  0 unresolved  needs review       no conflicts, blocked  2d ago   Add retries with backoff to the upload worker and…
acme/webapp#44  open   9f8e7d6  … 2/4 pending                    1 unresolved  changes requested  conflicts              20m ago  Bump the HTTP client
acme/webapp#45  open   0a0b0c0  no checks                        0 unresolved  no review rule     mergeable unknown      5m ago   Drop the legacy login page
4 PRs · 3 open, 1 draft · checks: 1 passing, 1 failing, 1 pending, 1 without checks · 1 conflicting, 1 mergeable unknown · 3 unresolved threads
```

Each line starts with the repo and number, the state and the head commit. Then it shows the checks,
the unresolved review threads and the review decision. It ends with whether the PR can merge, the
age of the last update and the title. prbots cuts long titles and long lists of failing checks,
and the line says how many more there are.

- **Name PRs**: numbers, which all belong to the one `-R` repo (default: the current repo), and
  PR URLs from any repos, in one call: `prbots list https://github.com/acme/webapp/pull/42
  https://github.com/acme/api/pull/7`.
- **List a repo**: `-R owner/repo` with no numbers lists its open PRs, newest update first. Give
  `-R` more than once for several repos. Filters work on these listings only: `--author LOGIN`,
  `--mine`, `--state open|closed|merged|all` (closed includes merged), `--limit N` (default 50;
  the totals line says how many matched).
- **Checks** count the latest run of each check, as `gh pr checks` does, so a failed run that a
  later run replaced does not count. A queued rerun counts as pending. To tell runs apart, `list`
  reads their workflow, so like `gh pr checks` it needs read access to Actions. Without that
  access, `list` exits 3 and says so. `prbots <PR>` and `wait` do not need it.
- **Exit**: 0 when prbots read every PR. 1 when a PR you named does not exist: it gets a
  `not found` line, and prbots prints the rest. 3 for a usage error or a failed read. A rate limit
  is always exit 3, never "no checks".
- `--json` gives `{prs, missing, listing, totals, graphql_calls}`. Each PR has `state`, `draft`, `head`,
  `base`, `merged_at`, `mergeable`, `merge_state`, `review_decision`, `checks{total, passed,
  failing, pending}` and `threads{total, unresolved}`. `prbots <PR> --json` has the same state
  fields at the top level.

## Orchestrating subagents

Don't paste a polling recipe into subagent prompts. On 2026-10-16 one did
(`… | grep -q Completed`, which also matches the *previous* commit's review) and each of its
13 subagents then wrote its own `wait-codex.sh`. Give them one line instead:

> Wait for the PR bots with `prbots wait <N> -R <repo> --trigger` (Bash run_in_background);
> merge only on CLEAN, or after addressing FIX/BLOCK — never on PENDING.

## Signals (if you must reason by hand — prbots already does this)

- **Codex**: one summary comment, edited in place, embeds
  `<!-- codex-review-state:v1 {"code_review":{"commit_sha":…,"status":"running"|"completed"|"failed","has_any_findings":…,"has_unresolved_findings":…}} -->`.
  Done for HEAD ⇔ `commit_sha == HEAD && status == completed`. Findings = review threads tagged
  `codex-code-review-finding` with a `P0`–`P3` badge, or one plain comment with that tag: per
  finding, a blob link to the reviewed commit and a badge. A clean run posts a "Didn't find any
  major issues" receipt + 👍. The state can flag findings for a new commit and post none: the
  open ones are then in the comment on an older commit, which prbots keeps open.
- **SAR**: `github-actions[bot]` comment `## ✅|⚠️|🚫|🟢 Architecture Review - <verdict>` with
  `**Severity**: N/4 | **Blockers**: bool`. Fresh only if posted after HEAD's commit / force-push.
- **Where they live (REST)**: Codex findings in `pulls/<PR>/comments` (or in one comment in
  `issues/<PR>/comments`), its formal review in `pulls/<PR>/reviews`; its summary comment and the
  SAR both in `issues/<PR>/comments`.
- **Logins**: REST = `chatgpt-codex-connector[bot]` / `github-actions[bot]`; GraphQL and
  `gh pr view --json comments` = `chatgpt-codex-connector` / `github-actions` (no `[bot]`).
  `gh pr view` *does* include both bots — a filter that expects the `[bot]` suffix there
  matches nothing, which makes it look as if the bots never commented.

## Limits

SHA-strict: a clean rebase also reads as "HEAD not reviewed" — re-trigger, or judge it and
say so. Reads the last 50 review threads. A reply does not clear a finding in a plain Codex
comment; only a new Codex review does, or a person who merges by hand.

`prbots list` reads every page of checks and review threads, up to 1,100 of each per PR. Past
that, the line says the count is a minimum (`5+ unresolved`), and checks it could not read
are never "passed" (`? 1100 read, none failing · more not read`). A `-R`
listing comes from GitHub search. Search can miss a PR opened a few seconds ago, so name that PR
to read it directly. The digest's `ci` line
counts every run of a check, also the replaced ones, as it did before `list` came.
