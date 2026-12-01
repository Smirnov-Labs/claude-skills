---
name: cleaning-merged-worktrees
description: Use when clearing out git worktrees whose pull request has merged, checking which worktrees are safe to delete, or setting up a weekly Orca cleanup automation, before removing worktrees by hand.
---

# Clean merged worktrees

`wtclean` removes linked git worktrees whose pull request merged and that hold nothing local. It decides what is safe to remove, not you. Run it instead of removing a worktree by hand, and read its report. Leave every worktree it keeps, unless the owner asks you to remove one.

## Run it

`wtclean` is on PATH where skillsync installed this skill. Otherwise call it by its full path, `<this skill's base directory>/bin/wtclean`. It needs `gh`, signed in to GitHub, and git 2.31 or newer. With an older git it stops with an error. On a host without `/proc`, such as macOS, it also needs `lsof`. It adds `~/.local/bin` to PATH, so it finds `gh` there under an Orca server too.

| Command | What it does | Exit codes |
|---|---|---|
| `wtclean` | Dry run. Prints what it would remove and what it keeps, with reasons. Changes nothing. | 0 done, 2 one or more errors, 3 usage |
| `wtclean --apply` | Removes, then prints the same report with what happened. | 0 done, 2 one or more errors, 3 usage |
| `wtclean --check` | For the precheck. Prints one line of counts. | 0 if something can go or something failed, 1 if there is nothing to do |

To clear out merged worktrees, run `wtclean`, read the report, then run `wtclean --apply`. `--apply` can take minutes, so run it with a long timeout or in the background. `--repo <path>` (repeatable) adds repos to the scan. Any checkout of a repository works as the path. A usage error prints `wtclean: usage error: <message>` to stderr and exits 3 in every mode, `--check` included.

wtclean scans the git repositories that Orca lists on this host, plus each `--repo`. It runs the Orca CLI in `ORCA_CLI_COMMAND`, else `orca-ide` on PATH. If neither exists but Orca looks installed, it stops with an error. Orca looks installed when `ORCA_USER_DATA_PATH` is set or `~/.config/orca` exists. Without Orca, it scans each `--repo`, or else the repository it runs in.

## The six conditions

A linked worktree goes only when all six hold. The main checkout never goes.

1. It is not locked, and is not an agent worktree (an `agent-*` directory or a `worktree-agent-*` branch).
2. GitHub has a merged pull request into the same repository, not from a fork, and no open one.
3. HEAD is that pull request's head commit or an ancestor of it, so every commit is on GitHub.
4. It holds nothing local: no changed tracked file, no untracked file, no ignored file except build output.
5. Nothing uses it: no Orca agent or terminal, no child workspace with an agent, no process working inside it.
6. Nobody touched it for 24 hours: its git index and HEAD log are more than a day old.

For conditions 2 and 3, wtclean first asks GitHub for the pull requests from the worktree's branch. Sometimes there is no branch to ask about: HEAD is detached, or no pull request into this repository comes from the branch. Then wtclean asks for the pull requests that hold the HEAD commit (`gh api repos/<owner>/<repo>/commits/<sha>/pulls`). So these can go:

- A detached worktree at a merged pull request's head, such as one made to review a pull request.
- A worktree on a branch of another name, such as `ready-12`, at a merged pull request's head or an ancestor of it.

Any open pull request that holds the commit keeps the worktree, from a fork or not. A commit that GitHub does not know keeps it, and so does a failed lookup. wtclean looks up each commit once per run, so ten worktrees at one commit cost one call.

No branch PR vouches for the commits that such a worktree made. So it also stays when its own logs and refs hold a commit that no branch, tag, remote branch, HEAD or PR head holds. A commit made on a detached HEAD, which then moved on, lives only there, and removing the worktree deletes them. wtclean reads:

- its HEAD log, with the old and the new commit of each entry,
- its own `refs/worktree`, `refs/bisect` and `refs/rewritten` refs, and their logs,
- its `ORIG_HEAD`.

`--apply` reads them again just before the removal.

An initialized submodule keeps a worktree, because git will not remove one without `--force`. So does a sparse checkout, because its skip-worktree entries count as local files. An unfinished bisect, rebase, merge, cherry-pick or revert keeps it too, because removing the worktree deletes that state. Orca listing the worktree twice keeps it too, and so does a child workspace that Orca does not list. Another checkout or an Orca workspace inside the worktree keeps it as well, because removing the worktree deletes it. The checkout can belong to any scanned repository, and the workspace can be idle. A folder above the worktree does not count. A problem with one worktree is a reason to keep it, not an error.

For each worktree that can go, `--apply` does this:

1. It checks conditions 4 to 6 again, with an unfinished git operation and what lies inside the worktree. When the PR came from the HEAD commit, it also checks again for commits that only the worktree holds. A worktree that fails the check stays.
2. It removes the worktree with Orca's `worktree rm` if Orca lists it, and with `git worktree remove` if not. A worktree that git refuses to remove stays.
3. It deletes the local branch, but only when the branch is at the PR head and no other worktree has it checked out. The rule is the same for a branch of another name. Its commit stays on GitHub as the pull request's head. A detached worktree has no branch to delete.

Orca's `worktree rm` answers only after the directory and git's entry are gone, and wtclean checks both anyway. With Orca 1.4.256 and 1.4.267, the child workspaces of a removed parent stay, as top-level workspaces. Orca 1.4.267's `worktree rm` also keeps the local branch.

## What it never does

This list covers only the commands that wtclean runs itself. On an older Orca server, Orca's `worktree rm` can do more, as Known gaps says.

- Use `--force`. Neither `git worktree remove` nor Orca's `worktree rm` gets it.
- Run a repository's Orca archive hooks. Orca's `worktree rm` gets no `--run-hooks`, so Orca skips them.
- Run `git worktree prune`.
- Delete a remote branch.
- Delete a local branch that is not at the PR head.
- Remove an `agent-*` or `worktree-agent-*` worktree.
- Remove a main checkout.

## Read the report

Each repository gets a `repo` line, then its worktrees. The `would remove` and `removed` lines come first, then the `kept` lines. wtclean prints each `would remove` and `removed` line at once, and the `kept` lines when it finishes the repository. A run that stops early still shows what it removed.

```text
skip  <path>: not a git repository
repo <main checkout> (<owner/repo> | no GitHub remote)
  build output  <path>, ... (wtclean.disposable)
  would remove  <path>  <branch>  #<n>
  removed       <path>  <branch>  #<n>; <what became of the branch>
  kept          <path>  <branch>: <reason>[ (merged #<n>)]
  error         <where>: <message>
wtclean: <n> to remove, <k> kept (<m> merged), <e> errors
```

- `skip` names an Orca repository that is missing or bare. It is not an error.
- `(no GitHub remote)` on a `repo` line means that its `origin` is not on GitHub. Every worktree there stays.
- `build output` lists the repository's `wtclean.disposable` paths. It appears only when the repository sets them.
- `<branch>` is `(detached)` for a worktree with a detached HEAD. `#<n>` is the merged PR, found from the branch or from the HEAD commit.
- `would remove` appears in a dry run. `removed` appears after `--apply`.
- `(merged #<n>)` ends a `kept` line when the branch has a merged PR. Something else keeps the worktree, so read the reason.
- `error` is a failure of `gh`, the Orca CLI, `git worktree list` or wtclean itself. `<where>` is the repository that wtclean was scanning, or `wtclean` when the failure came first. A failure during the removal of a worktree puts that worktree's path at the start of `<message>`. Check that worktree, because the removal can have stopped halfway. The run stops there, and the report still lists the removals that came before.
- The last line counts the run. A dry run says `<n> to remove`, and `--apply` says `<n> removed`. `<m> merged` counts the kept worktrees that have a merged PR.
- `--check` prints only `wtclean: <n> can go, <e> errors`.

A `removed` line ends with what became of the local branch:

- `deleted branch <b> (was <sha>)`: the branch was at the PR head.
- `no branch: HEAD was detached`: there was no branch to delete.
- `branch <b> was already deleted`: the branch was gone after the removal. Some Orca versions delete a merged branch themselves in `worktree rm`.
- `kept branch <b>: another worktree has it checked out`.
- `kept branch <b>: it is at <sha>, not the PR head <sha>`.
- `kept branch <b>: <git's message>`: git refused to delete it.
- `branch <b>: not checked (<error>)`: git failed or timed out after the removal, so wtclean left the branch alone. The run goes on.

A `kept` line gives one reason. The first failing check names it, in this order:

| Reason | What it means |
|---|---|
| `directory missing` | git lists the worktree, but its folder is not where git expects it. wtclean never runs `git worktree prune`, which drops the entry. If the repository moved, its worktrees can have moved with it, so look under the moved checkout first. If they are there, run `git worktree repair <their new paths>` in the moved checkout to link them again. A prune would cut those folders off from git. |
| `locked` | It has a lock. |
| `agent worktree (agent-* or worktree-agent-*)` | The name marks it as an agent's worktree. |
| `git cannot read it` | `git rev-parse HEAD` fails in it. |
| `no GitHub remote` | The repository's `origin` is missing or is not on github.com. |
| `too many pull requests from this branch to check them all` | `gh pr list` gave 100 PRs for the branch, its limit, so the list can leave out an open one. |
| `GitHub does not know commit <sha>` | HEAD is detached, or the branch has no PR, and GitHub has never seen the HEAD commit. It exists only here. |
| `GitHub lookup of commit <sha> failed: ...` | The lookup of the HEAD commit's PRs failed, or the check of HEAD against a PR head failed, or a PR record was malformed. The rest is the error. It keeps the worktree, and it is not an error of the run. |
| `too many pull requests hold this commit to check them all` | The lookup of the HEAD commit gave 100 PRs, its limit, so it can leave out an open one. |
| `open pull request #<n>` | The branch has an open PR, or the HEAD commit is in one. |
| `no merged pull request` | GitHub has no merged PR from this branch into this repository, and none that holds the HEAD commit. A fork PR does not count. |
| `commits not in the pull request` | HEAD holds a commit that no merged PR holds. A detached worktree at a squash commit on `main` gets this reason: the PR that it came from does not hold that commit. |
| `its own logs and refs hold <n> commits that no branch, tag or remote branch holds` | The PR came from the HEAD commit, not the branch. The worktree's HEAD log, its own refs or its `ORIG_HEAD` hold commits that nothing else holds. Removing the worktree loses them. `git could not read its own logs and refs` keeps it too. |
| `its refs are not stored as files, so wtclean cannot read its logs` | The PR came from the HEAD commit, and the repository stores its refs in another format, such as reftable. wtclean reads only the files format. |
| `another checkout lies inside it: <path>` | The main checkout or a linked worktree of a scanned repository is inside this worktree. Removing this worktree deletes it. |
| `an Orca workspace lies inside it: <path>` | Orca lists a workspace inside this worktree, whether or not it is in use. Removing this worktree deletes it. |
| `local files: ...` | Condition 4 fails. The rest says why: `<n> changed tracked files`, `<n> untracked files`, `ignored files that are not build output: <names>`, `<n> tracked files are marked assume-unchanged or skip-worktree, so status cannot vouch for them`, `git could not inspect it` or `git could not read its index flags`. |
| `initialized submodules` | It holds an initialized submodule. |
| `unfinished git operation: <name>` | A bisect, rebase, merge, cherry-pick or revert waits in it. `git could not check it for an unfinished operation` keeps it too. |
| `Orca lists it more than once` | Orca's list holds the same path twice, so wtclean doubts Orca's view of it. |
| `in use: ...` | Condition 5 fails. The rest says what uses it: `<n> agents in Orca` (any state), `<n> live terminals`, `terminals Orca cannot verify`, `a terminal is attached`, `a child workspace has an agent`, `a child workspace Orca did not list` or `process <pid> (<name>) works in it`. |
| `touched in the last 24 hours` | Condition 6 fails. |
| `git refused the removal: ...` | `--apply` only. git refused, or exited 0 and left the directory in place. The worktree stays. |

Tell the user what wtclean removed, and why it kept each worktree that has a merged PR. Do not clear a reason yourself by discarding files or stopping an agent. Ask the owner.

## Extra build output for one repository

Some repositories leave ignored files that are not on wtclean's list, such as generated code or review reports. Each one keeps the worktree, with `local files: ignored files that are not build output: <names>`. If a build or a tool can always write these files again, the owner can add their paths to the repository's local git config:

```sh
git -C <any checkout> config --local --add wtclean.disposable gen/
git -C <any checkout> config --local --add wtclean.disposable .reports/
git -C <any checkout> config --local --add wtclean.disposable schema.json
```

- Each value is a path from the worktree root. A folder ends with `/`, and counts with everything inside it. Anything else names one file.
- `gen/` means `<worktree>/gen/`, not a `gen/` folder deeper down. Add each deeper one by its full path.
- An empty value, an absolute path and a path with `.` or `..` in it do not count.
- Only the repository's own config file counts (`--local`). The main checkout and every linked worktree share it. wtclean never reads the global config or a committed file, so a repository needs no change in git to use this.
- `git config --local --get-all wtclean.disposable` lists the values, and `git config --local --unset-all wtclean.disposable` removes them.

The paths count only when git ignores them. An untracked file that git does not ignore keeps the worktree anyway.

## Orca's own cleanup rules

Orca has cleanup rules of its own, which you set in Orca settings. wtclean does not read or change them. `"$ORCA_CLI_COMMAND" workspace cleanup preview --json` lists what they can remove now. It removes nothing, and `rows[].evaluation` says why each other workspace stays. Orca's rules are not wtclean's six conditions, so read that preview before you turn them on beside wtclean.

## Weekly Orca automation

An Orca automation can run `wtclean --apply` each week and post the result as a workspace comment. The run needs a folder workspace: an empty directory that Orca lists as a workspace, not a git worktree. Make an empty directory `<dir>` and add it to Orca first, with `orca-ide repo add --path <dir> --kind folder --json`. Its sidebar comment shows the last result.

Give the automation this prompt:

```text
Weekly worktree cleanup on this host. Do exactly these steps, then stop.

1. Run "$HOME/.local/bin/wtclean" --apply once, with a 10-minute timeout. Keep its full output and its exit status. If the command is missing or does not start, use exit status 127 and its error as the output. If the timeout stops it, treat that as a nonzero exit status.
2. Set this workspace's comment to one line. If wtclean printed its last line ("wtclean: R removed, K kept (M merged), E errors"), run: "$ORCA_CLI_COMMAND" worktree set --worktree current --comment "wtclean <today, YYYY-MM-DD>: R removed, M merged kept, E errors" --json. Otherwise use the comment "wtclean <today>: did not finish".
3. If the exit status is not 0, also run: "$ORCA_CLI_COMMAND" worktree set --worktree current --unread --json
4. End with wtclean's full output as your last message.

Do not remove, edit, move, commit or push anything yourself, and run no other commands. wtclean alone decides what is safe to remove.
```

Create the automation with this command. Replace `<dir>` with the path of that empty directory, and `<tz>` with your time zone's IANA name, such as `UTC`. The prompt holds double quotes, so save it to a file and pass it as `--prompt "$(cat <file>)"`. Where `ORCA_CLI_COMMAND` is set, use `"$ORCA_CLI_COMMAND"` in place of `orca-ide`, here and in `repo add` above.

```sh
orca-ide automations create --json --name "Worktree cleanup" \
  --provider claude --extra-agent-args="--model sonnet" \
  --workspace path:<dir> --workspace-mode existing --fresh-session \
  --trigger weekly --day 0 --time 09:00 --timezone <tz> \
  --precheck '[ "$("$HOME/.local/bin/wtclean" --check 2>&1)" != "wtclean: 0 can go, 0 errors" ]' --precheck-timeout 600 \
  --disabled --prompt "<the prompt above>"
```

`--disabled` creates the automation switched off. Run `wtclean` by hand and read its report, then enable the automation in Orca. `--day 0` is Sunday. Change `--day`, `--time` and `--timezone` to suit.

The precheck runs `wtclean --check` before each run. It skips the run when the output is exactly `wtclean: 0 can go, 0 errors`. A missing or broken `wtclean` prints something else, so the run still starts and Claude reports the failure. Orca also skips the run when the precheck itself fails or times out. Orca refuses a `--precheck-timeout` over 600 seconds. `wtclean --check` takes about a minute on a host with 140 worktrees.

After a run, the workspace comment reads `wtclean <YYYY-MM-DD>: R removed, M merged kept, E errors`, or `wtclean <YYYY-MM-DD>: did not finish`. A week the precheck skips leaves the comment as it was. Orca marks the workspace unread after every run, when the run's agent finishes. So an unread workspace does not mean that the run failed. Read the error count in the comment.

## Known gaps

- Ignored files inside `node_modules`, `dist`, `build` and the rest of `prland`'s list of build and cache folders count as build output, and go with the worktree. So do the files that `flutter pub get` and `flutter build` write, such as `.dart_tool/` and `GeneratedPluginRegistrant.java`, and the repository's `wtclean.disposable` paths. An Android `local.properties` counts only when it holds just the keys that Android Studio and Flutter write, such as `sdk.dir` and `flutter.sdk`. Any other key, an API key for one, keeps the worktree. A folder that is not on the list counts when every ignored file in it counts. If one does not, the `kept` line names that file, not the folder.
- A failed lookup of a HEAD commit keeps the worktree with its reason, but it is not an error. So `--check` does not count it, and the weekly run can skip a week when every lookup failed. Read the `kept` lines of a dry run.
- A squash merge makes a new commit on `main`, and its PR does not hold that commit. So a detached worktree at a commit on `main` stays, with `commits not in the pull request`.
- In a repository that stores its refs as reftable (`extensions.refStorage`), wtclean cannot read a worktree's logs. So a worktree whose PR came from the HEAD commit stays there.
- wtclean reads the worktree's own logs and refs only when the PR came from the HEAD commit. For a branch with its own merged PR, a commit that was made on a detached HEAD there, and then left, goes with the worktree. So does a commit that a reset dropped from the branch.
- For a commit that is already on the default branch, GitHub lists only the merged PR that brought it there, not open ones. So an open PR into another branch that holds the commit does not keep the worktree. Every commit of such a worktree is on the default branch, so its removal loses no commit.
- wtclean does not see a checkout of a repository that it does not scan, when that checkout lies inside a worktree's build or cache folder, or inside a `wtclean.disposable` folder. The checkout goes with the worktree.
- On an older Orca server, one that cannot be told to keep the branch, Orca's `worktree rm` follows Orca's own branch rule. It can delete a merged local branch, and Orca's code suggests that it can also prune stale worktree entries. wtclean's branch rule and its promise never to prune cover only the commands that wtclean runs.
- Only the 24-hour check protects a worktree that an idle agent in another workspace used through `git -C`.
- The process check reads `/proc`. Where there is no `/proc`, as on macOS, it asks `lsof`. With neither, the first worktree that reaches the process check stops the run with exit 2, so wtclean removes nothing. A failed `lsof` run does the same. prland runs the same check.
- The process check skips other users' processes, and same-user processes it cannot read.
- The process check compares real paths, so it does not see a process that works in the worktree through a bind mount.
- wtclean ignores fork PRs, so a clone whose `origin` is a fork keeps its worktrees.
- A tool error stops the run at the first error, and wtclean does not scan the worktrees after it.
- `git worktree remove` and Orca's `worktree rm` get 10 minutes, and every other call gets 2 minutes. A removal that times out stops the run with an error that names the worktree, and can leave it half deleted. If tracked files are gone, later runs keep it until someone cleans it up by hand.
- A sidebar comment whose date stops advancing means the weekly run did not finish, its agent could not start, or the precheck skipped it. An agent that cannot start, such as Claude that is not logged in on that host, leaves the comment as it was, and Orca still lists the run as `completed`. The precheck skips a week when nothing can go, and when it fails or times out. Check `automations runs --id <automation-id>`. A skipped week shows as `skipped_precheck`.
