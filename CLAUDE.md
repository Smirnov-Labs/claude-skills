---
description: Project configuration and memory bank system for Claude Code
alwaysApply: true
---

# Project Configuration

This file contains project-specific intelligence and configuration for Claude Code sessions.

## Memory Bank

`.claude/memory-bank/` is the starter template's Memory Bank (see the README). In claude-skills its files are blank templates, so do not read them: this file and `ARCHITECTURE.md` hold this repo's context. In a project made from the template, fill them in. Then read them at the start of each session, in this order: `projectbrief.md`, `productContext.md`, `systemPatterns.md`, `techContext.md`, `activeContext.md`, `progress.md`.

## Elegance Demand

For non-trivial changes, pause and ask yourself: is there a more elegant solution? If your plan feels hacky, step back and rebuild it properly. Elegant code is simple, clear, and does not fight the architecture.

If you encounter pre-existing issues in code you're touching, be a good citizen and clean them up too. Leave the codebase better than you found it.

## Project Intelligence

This section grows as patterns and preferences are discovered during work on this project.

### Project-Specific Patterns
- How skillsync works, and the shared Codex and PR-bot patterns: see `ARCHITECTURE.md`.

### User Preferences
- The maintainer puts speed and ease of use first, not publishing everything. Generic skills come here. Anything private goes to the maintainer's private skills repo.
- Skills reach machines only through skillsync. Not through dotfiles, and not through `/plugin install` on a machine where `settings.json` is a dotfiles symlink.
- Plain English in anything a reader acts on. Run `python3 skills/de-slopping/ste_lint.py <file>` on PR and commit text, and fix every hard finding.

### Lessons Learned
- A skill that calls a CLI breaks when the CLI changes. codex-cli 0.163 removed `--full-auto`. With `2>/dev/null`, the exit status 2 became an empty result, and the skill carried on without Codex. Keep stderr in a log and check the exit status.
- Pinned model names go stale: `gpt-5.4-codex`, then `gpt-5.5`. Pin with a fallback, and keep a dated table of the models that you tested.
- The Architect-Gate review blocks indirect hints of private work too: "a private repo", the name of a private feature, step numbers from a private plan (#13).

### Known Gotchas
- **The working clone can be live.** On an authoring machine, the skillsync source is a symlink to the working clone. Every Claude Code session on that machine loads the files that are checked out. Never switch branches in that clone. Do PR work in a worktree. Inside an Orca terminal (`ORCA_CLI_COMMAND` is set), create it with `"$ORCA_CLI_COMMAND" worktree create --repo path:<working clone> --name <dir> --branch <branch> --base-branch origin/main --json`, and read its path and id from the result. Then close the shell Orca opens there, so the worktree does not look busy later: `"$ORCA_CLI_COMMAND" terminal close --worktree id:<id> --all --json`. If the create fails, say so and use git. When the PR is open, link it to that worktree and set its card to in review, as the watching-pr-bot-reviews skill says, with `--worktree path:<worktree>`. prland marks the card completed. Outside Orca, use `git worktree add -b <branch> /tmp/<dir> origin/main`. Other sessions can have uncommitted edits in the clone. Leave them alone.
- **`prbots` waits for Codex by default**, and Codex is not enabled here. Use `prbots wait <PR> --need sar,ci --trigger`.
- **The review does not run again on push.** `--trigger` or an `@architect-run` comment starts it.
- **bash 3.2 cannot parse `X=$(cat <<'EOF' … EOF)` when the text holds quotes or parentheses**, such as a jq program. Until 2026-12-25, prbots did not start under macOS `/bin/bash` for this reason. Use `IFS= read -r -d '' X <<'EOF' || true` instead.

### Effective Approaches
- **Test a skill change like code.** First run the old instructions as written, and watch them fail. Then copy the code blocks out of the new SKILL.md and run them with only the placeholders filled in. (#9 and #15 were tested this way.)
- **Leak-scan before every push.** Run `detect-secrets scan <files>`. Also grep the added lines for client names, internal hostnames, RFC1918 IPs, private repo names, tokens and home-directory paths.
- **After a change to `bin/skillsync`,** run `tests/skillsync.sh`. On macOS, also run it under `/bin/bash` (3.2).
- **After a change to `codex-review`,** run `tests/codex-review.sh`. A fake `codex` on PATH plays each failure the real one has shown.
- **After a change to `prland`,** run `tests/prland.sh`. Fake `gh`, `prbots` and Orca CLI on PATH, real git repos and worktrees in a temp dir. A `sleep` inside a worktree plays the busy process, and a fake `lsof` plays macOS. prland and wtclean hold the same `cwd_users()` and the same build-output rules, and the test fails if they differ.
- **After a change to `prbots`,** run `tests/prbots.sh`. A fake `gh` on PATH serves snapshots of one PR's Codex comments, and prland runs through it. A small Python GitHub in the same fake answers the batched queries of `prbots list` and counts the calls.
- **To test a shell script under bash 3.2 on Linux,** run the suite in the `bash:3.2` container: `docker run --rm -v "$PWD":/src:ro bash:3.2 sh -c 'apk add --no-cache jq python3 git >/dev/null; bash /src/tests/<suite>.sh'`. Its tools are busybox, not BSD, so the macOS run is still yours to do.
- **After a change to `cc-sessions`,** run `tests/cc-sessions.sh`. It builds synthetic transcripts and never reads your real ones.
- **After a change to `add-to-claude-link`,** run `tests/add-to-claude-link.sh`. It decodes each format in Python before it compares, so a stray `&amp;` or a `+` for a space fails it.
- **After a change to `latest-version`,** run `tests/latest-version.sh`. A local fake server plays the GitHub API and a registry with a token challenge, and a fake `gh` lends a token (`gh auth token`).
- **After a change to `tp-scan`,** run `tests/tp-scan.sh`. It builds one synthetic repo per pattern in a temp dir, and canary files prove that the scan ran nothing.
- **After a change to `nonstop`,** run `tests/nonstop.sh`. It runs the Stop hook and the turn-on and turn-off commands from SKILL.md with a temporary HOME and two fake sessions, in bash and, if it is installed, zsh.
- **After a change to `wtclean`,** run `tests/wtclean.sh`. It uses real git repos in a temp dir, with a fake `gh` and a fake Orca CLI on PATH. A `sleep` inside a worktree plays the busy process, and a fake `lsof` plays macOS.
- **After a change to `ios-ship`, `ios-asc` or `ios-sim-verify`,** run `tests/ios-ship.sh`, `tests/ios-asc.sh` and `tests/ios-sim-verify.sh`. Fake Xcode tools (`xcodebuild`, `xcrun`, `codesign`, `security`, `sysctl`) on PATH and a local fake App Store Connect API stand in for the Mac and Apple, so the suites run on Linux. A sleeper named `log stream` plays the process altool leaves behind. No suite runs real Xcode: before you trust a change to an `xcodebuild` or `simctl` call, run it once on a Mac.
- **CI runs every suite on each PR.** `.github/workflows/tests.yml` runs each `tests/*.sh` as its own job on every PR and every push to main. A new suite runs there with no change to the workflow. If a suite needs a tool that the runner lacks, add the tool to the workflow's install step. CI runs on Ubuntu only, so the macOS run of `tests/skillsync.sh` under `/bin/bash` is still yours to do.
- **Merges:** `prland <PR> --need sar,ci` (the pr-land skill): squash, with a subject that ends in `(#N)`, then the branch and worktree go. Machines pick up main at their next `skillsync`.

---

## Skills

This repo is **public**, so it only holds skills anyone may read. A skill that mentions clients, internal hosts or IPs, private repos, credentials, or real business data goes in the maintainer's private skills repo instead. The Architect-Gate review blocks such content here (`.github/claude/prompts/02-public-skills-repo.prompt.md`).

How skillsync works, and why it is built that way: `ARCHITECTURE.md`.

### Structure

- **`skills/<name>/`** -- one directory per skill:
  - `SKILL.md` -- YAML frontmatter (`name` matching the directory, and a `description` saying when to use it; new skills start it with "Use when") and the skill prompt
  - supporting reference files
  - `bin/` (optional) -- executables the skill calls. skillsync links them onto PATH, so names must be unique across the repo
  - `UPSTREAM` -- only on vendored third-party skills (source, commit, license). Update them by re-copying from upstream, not by editing. A fork such as `nonstop` also lists its local changes in `UPSTREAM`, and an update keeps them
- **`bin/skillsync`** -- symlinks every skill from every skills repo cloned under `~/.local/share/skillsync/` into `~/.claude/skills/`, and every `bin/` executable into `~/.local/bin/`. Codex and Antigravity get only the skills named in `~/.config/skillsync/codex.allow` and `agents.allow` (see `ARCHITECTURE.md`). It must never name a specific repository (that is what keeps private repos private) and must stay compatible with bash 3.2. After changing it, run `tests/skillsync.sh` (sandboxed; it never touches your real directories).
- **`.claude-plugin/marketplace.json`** -- some of the same skills as Claude Code plugins, for people who install with `/plugin`. The maintainer's machines use skillsync instead; listing a new skill here is optional.

### Installing

```bash
git clone -q https://github.com/Smirnov-Labs/claude-skills ~/.local/share/skillsync/claude-skills \
  && ~/.local/share/skillsync/claude-skills/bin/skillsync
```

After that, `skillsync` pulls and relinks, and `skillsync add <git-url>` adds another skills repo (a private one, on machines that can clone it). On an authoring machine, make the source a symlink to your working clone so edits are live: `ln -s <working clone> ~/.local/share/skillsync/claude-skills`.

### Current Skills

| Skill | Purpose |
|-------|---------|
| `presentation-blueprint` | Build pitch/technical/update decks end-to-end (analyze → strategize → outline → style → render) |
| `codex-review` | One read-only Codex review of a plan, spec, diff or prompt: pinned model with a fallback, a parsed verdict and exit status |
| `codex-plan-review` | Send the current plan to Codex through `codex-review` for an independent architectural review |
| `detect-overengineering` | Audit a plan document for LLM-style overengineering — rubric pass + Codex adversarial pass + merged findings with proposed edits |
| `git-recon` | 12-month git-history health check — churn, bus factor, bug hotspots, velocity, firefighting |
| `evaluating-third-party-tools` | Is an outside repo or tool useful to us? Clone it without running it, scan it with `tp-scan`, check health and fit, give an Adopt, Trial or Skip verdict |
| `mining-claude-sessions` | `cc-sessions`: find and resume a past session, sum one up, or count usage across sessions, with masked output |
| `watching-pr-bot-reviews` | Wait for and read the PR bots (Codex, SAR, CI) with `prbots` instead of hand-written pollers; `prbots list` for the state of many PRs instead of `gh pr view` and `gh pr checks` |
| `pr` | `/pr`: commit, push, open or update the PR, after checking what the push will carry (user-invoked only) |
| `pr-fix` | `/pr-fix`: loop on a PR — fix CI and review feedback, push, wait with `prbots`, repeat until clean (user-invoked only) |
| `pr-land` | Merge a PR once `prbots` says CLEAN, confirm MERGED, then remove its own worktree and branch and sync main (`prland`) |
| `cleaning-merged-worktrees` | `wtclean`: remove worktrees whose PR merged and that hold nothing local; weekly Orca automation recipe |
| `finding-latest-versions` | `latest-version`: the newest GitHub release or container image tag, sorted as versions, and image digests |
| `ios-testflight-release` | `ios-ship` (archive a clean snapshot of HEAD, check, upload to TestFlight) and `ios-asc` (one blocking wait, add to an internal group, What to Test) |
| `ios-simulator-verify` | `ios-sim-verify`: build and run on a private temporary simulator, screenshots in light, dark and Dynamic Type sizes, deleted on exit |
| `bd-to-br-migration` | Migrate docs from bd (beads) to br (beads_rust) |
| `debugging-kubernetes-rollouts` | Debug failed Kubernetes rollouts and ArgoCD / GitOps sync problems |
| `debugging-nodejs-apps` | Systematic debugging of Node.js startup, dependency, and runtime failures |
| `operating-frappe-on-kubernetes` | Operate, upgrade, and debug Frappe / ERPNext on Kubernetes: config on the sites PVC, first-site bootstrap, major-version upgrades, Error Log / email / PDF debugging |
| `hyprland-lua` | Script, control, and debug a Hyprland compositor configured in Lua |
| `adding-an-add-to-claude-button` | Build the "Add to Claude" link for a remote MCP server, and the README, HTML or React button around it (`add-to-claude-link`) |
| `de-slopping` | Cut hedges and filler from written deliverables; bundles a Simplified Technical English linter (`ste_lint.py`) and an optional `slop_guard` Stop hook |
| `minto-pyramid` | Frame substantive investigations before tools; restructure drafts with the conclusion first (Minto Pyramid) |
| `writing-owner-updates` | Status updates for the owner or another non-technical reader: overall state first, then the one decision, under 150 words, no ticket numbers or agent-tooling words |
| `humanizer` | Remove signs of AI-generated writing (forked: `UPSTREAM` lists the local changes) |
| `nonstop` | Autonomous work mode driven by a Stop hook, one flag per session (forked: `UPSTREAM` lists the local changes and the hook line) |

### Adding a New Skill

1. Create `skills/<skill-name>/SKILL.md` with YAML frontmatter; put reference files and any `bin/` executables alongside.
2. Workflow skills that take over a session get a `<SUBAGENT-STOP>` block right after the frontmatter (see `git-recon`). Leave it off tool and reference skills that subagents are meant to use, such as `watching-pr-bot-reviews`.
3. Run `skillsync link` and check the skill shows up in a new Claude Code session.
4. Open a PR; the Architect-Gate review checks it for private material.

### Project Commands

`.claude/commands/` holds commands that only exist inside this repo: `/plan`, `/loop-review`, `/memory`. Anything meant for every machine belongs in `skills/`, which is why `/pr-fix` and `/pr` moved there. A personal skill wins over a project command with the same name, so the `pr` skill reads a repo's own `.claude/commands/pr.md` first and keeps its rules.

---

## Architect-Gate: Automated Architecture Review

This project has an automated "Senior Architect in CI" that reviews every PR for architectural consistency and anti-patterns.

**Location**: `.github/claude/` contains prompts and workflow
**Documentation**: See `.github/claude/README.md` for full details

### What It Does
- Runs on every PR automatically
- Reviews changes against CLAUDE.md
- Checks for 10+ categories of anti-patterns
- Enforces Project-specific architectural invariants
- Posts System Architecture Review (SAR) as PR comment
- Blocks merge if severity ≥ 3 or blockers present

### Rules Enforced

This repo's rules live in `.github/claude/prompts/02-public-skills-repo.prompt.md`:
1. **Nothing private** (blocker): no client names, internal hosts or IPs, private repo names, credentials, or real business data.
2. **Skill layout**: `skills/<name>/SKILL.md` with a matching `name`; `bin/` names unique; `bin/skillsync` names no repository.
3. **Vendored skills**: keep the upstream `LICENSE`; update by re-copying from upstream.

### Testing Locally
```bash
# Test prompt composition
./.github/claude/test-prompt-composition.sh

# Review composed prompt
less .architect-gate-test/full-prompt.md

# Test with ACT (requires ANTHROPIC_API_KEY)
act pull_request -s ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY
```

### For PR Authors
- Review SAR comment for specific issues
- Address blocker items before merge
- Push new commits to re-trigger review
- Comment `@architect-run` to manually re-trigger

---
